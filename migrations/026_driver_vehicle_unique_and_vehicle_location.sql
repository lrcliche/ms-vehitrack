BEGIN;

-- 026 · un vehículo activo por conductor + ubicación editable de vehículo.
-- Un conductor no puede tener dos filas activas en business.driver_vehicle.
-- La ubicación de vehículo se guarda en business.vehicle_location y, si hay
-- device activo, también como última telemetría en tracking.position.
-- Lecturas: telemetría primero; si no hay, vehicle_location.

INSERT INTO public.position_source (id, name, trust_weight) VALUES
  ('manual', 'Manual / enterprise', 0.70)
ON CONFLICT (id) DO NOTHING;

-- Cierra duplicados activos por conductor (deja la asignación más reciente).
WITH ranked AS (
    SELECT id,
           ROW_NUMBER() OVER (
               PARTITION BY driver_id
               ORDER BY assigned_at DESC, id DESC
           ) AS rn
      FROM business.driver_vehicle
     WHERE unassigned_at IS NULL
)
UPDATE business.driver_vehicle dv
   SET unassigned_at = now()
  FROM ranked r
 WHERE dv.id = r.id
   AND r.rn > 1
   AND dv.unassigned_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS driver_vehicle_active_driver_uidx
    ON business.driver_vehicle (driver_id)
 WHERE unassigned_at IS NULL;

CREATE TABLE IF NOT EXISTS business.vehicle_location (
    tenant_id uuid NOT NULL REFERENCES public.tenant(id),
    vehicle_id uuid NOT NULL,
    latitude double precision NOT NULL CHECK (latitude BETWEEN -90 AND 90),
    longitude double precision NOT NULL CHECK (longitude BETWEEN -180 AND 180),
    accuracy_m numeric CHECK (accuracy_m IS NULL OR accuracy_m BETWEEN 0 AND 1000),
    recorded_at timestamptz NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, vehicle_id),
    FOREIGN KEY (vehicle_id, tenant_id) REFERENCES business.vehicle(id, tenant_id)
);
REVOKE ALL ON business.vehicle_location FROM PUBLIC;

-- Ubicación efectiva del vehículo: tracking.position (device activo) → vehicle_location.
CREATE OR REPLACE FUNCTION business.fnc_resolve_vehicle_location(
    p_tenant_id uuid,
    p_vehicle_id uuid
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, business, device, tracking
AS $$
DECLARE
    v_lat double precision;
    v_lon double precision;
    v_accuracy numeric;
    v_recorded_at timestamptz;
    v_source text;
BEGIN
    SELECT ST_Y(pos.geom)::double precision,
           ST_X(pos.geom)::double precision,
           pos.accuracy_m,
           pos.recorded_at
      INTO v_lat, v_lon, v_accuracy, v_recorded_at
      FROM business.vehicle_device vd
      JOIN device.device dev
        ON dev.id = vd.device_id
       AND dev.tenant_id = vd.tenant_id
       AND NOT dev.is_blocked
      JOIN LATERAL (
            SELECT p.geom, p.accuracy_m, p.recorded_at
              FROM tracking.position p
             WHERE p.tenant_id = vd.tenant_id
               AND p.device_id = vd.device_id
             ORDER BY p.recorded_at DESC
             LIMIT 1
      ) pos ON true
     WHERE vd.tenant_id = p_tenant_id
       AND vd.vehicle_id = p_vehicle_id
       AND vd.unassigned_at IS NULL
     LIMIT 1;
    IF FOUND THEN
        v_source := 'telemetria';
    ELSE
        SELECT vl.latitude, vl.longitude, vl.accuracy_m, vl.recorded_at
          INTO v_lat, v_lon, v_accuracy, v_recorded_at
          FROM business.vehicle_location vl
         WHERE vl.tenant_id = p_tenant_id
           AND vl.vehicle_id = p_vehicle_id;
        IF NOT FOUND THEN
            RETURN NULL;
        END IF;
        v_source := 'manual';
    END IF;

    RETURN jsonb_build_object(
        'lat', v_lat,
        'lon', v_lon,
        'accuracy_m', v_accuracy,
        'recorded_at', v_recorded_at,
        'fuente', v_source
    );
END;
$$;

CREATE OR REPLACE PROCEDURE business.prc_assign_enterprise_driver_vehicle(
    p_tenant_id uuid,
    p_actor_user_id uuid,
    p_actor_tenant_user_id uuid,
    p_driver_id uuid,
    p_vehicle_id uuid,
    INOUT p_result jsonb
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, business
AS $$
DECLARE
    v_driver business.driver%ROWTYPE;
    v_vehicle business.vehicle%ROWTYPE;
    v_existing_vehicle_id uuid;
    v_link_id uuid;
BEGIN
    PERFORM business.fnc_assert_enterprise_permission(
        p_tenant_id, p_actor_user_id, p_actor_tenant_user_id, 'fleet.write'
    );
    IF p_driver_id IS NULL OR p_vehicle_id IS NULL THEN
        RAISE EXCEPTION 'driver_id and vehicle_id are required' USING ERRCODE = 'VT060';
    END IF;

    SELECT * INTO v_driver
      FROM business.driver
     WHERE id = p_driver_id AND tenant_id = p_tenant_id
     FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'driver not found' USING ERRCODE = 'VT052';
    END IF;
    IF NOT v_driver.is_active THEN
        RAISE EXCEPTION 'driver is not active' USING ERRCODE = 'VT075';
    END IF;

    SELECT * INTO v_vehicle
      FROM business.vehicle
     WHERE id = p_vehicle_id AND tenant_id = p_tenant_id
     FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'vehicle not found' USING ERRCODE = 'VT052';
    END IF;
    IF NOT v_vehicle.is_active THEN
        RAISE EXCEPTION 'vehicle is not active' USING ERRCODE = 'VT075';
    END IF;

    -- Validación lógica ANTES del UNIQUE: un conductor no puede tener dos vehículos activos.
    SELECT dv.vehicle_id INTO v_existing_vehicle_id
      FROM business.driver_vehicle dv
     WHERE dv.tenant_id = p_tenant_id
       AND dv.driver_id = p_driver_id
       AND dv.unassigned_at IS NULL
     FOR UPDATE;
    IF FOUND THEN
        IF v_existing_vehicle_id = p_vehicle_id THEN
            p_result := jsonb_build_object(
                'driver_id', p_driver_id,
                'vehicle_id', p_vehicle_id,
                'already_assigned', true
            );
            RETURN;
        END IF;
        RAISE EXCEPTION 'driver already has an active vehicle' USING ERRCODE = 'VT076';
    END IF;

    BEGIN
        INSERT INTO business.driver_vehicle (tenant_id, driver_id, vehicle_id, assigned_at)
        VALUES (p_tenant_id, p_driver_id, p_vehicle_id, now())
        RETURNING id INTO v_link_id;
    EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'driver already has an active vehicle' USING ERRCODE = 'VT076';
    END;

    p_result := jsonb_build_object(
        'id', v_link_id,
        'driver_id', p_driver_id,
        'vehicle_id', p_vehicle_id,
        'already_assigned', false,
        'assigned_at', now()
    );
END;
$$;

CREATE OR REPLACE PROCEDURE business.prc_unassign_enterprise_driver_vehicle(
    p_tenant_id uuid,
    p_actor_user_id uuid,
    p_actor_tenant_user_id uuid,
    p_driver_id uuid,
    INOUT p_result jsonb
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, business
AS $$
DECLARE
    v_count integer;
    v_vehicle_id uuid;
BEGIN
    PERFORM business.fnc_assert_enterprise_permission(
        p_tenant_id, p_actor_user_id, p_actor_tenant_user_id, 'fleet.write'
    );
    IF p_driver_id IS NULL THEN
        RAISE EXCEPTION 'driver_id is required' USING ERRCODE = 'VT060';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM business.driver d
         WHERE d.id = p_driver_id AND d.tenant_id = p_tenant_id
    ) THEN
        RAISE EXCEPTION 'driver not found' USING ERRCODE = 'VT052';
    END IF;

    UPDATE business.driver_vehicle
       SET unassigned_at = now()
     WHERE tenant_id = p_tenant_id
       AND driver_id = p_driver_id
       AND unassigned_at IS NULL
    RETURNING vehicle_id INTO v_vehicle_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;

    p_result := jsonb_strip_nulls(jsonb_build_object(
        'driver_id', p_driver_id,
        'vehicle_id', v_vehicle_id,
        'unassigned', v_count > 0
    ));
END;
$$;

CREATE OR REPLACE FUNCTION business.fnc_list_enterprise_vehicles(
    p_tenant_id uuid, p_actor_user_id uuid, p_actor_tenant_user_id uuid,
    p_status text, p_min_capacity integer, p_search text, p_page integer, p_limit integer
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, business, device, tracking
AS $$
DECLARE v_status text; v_total integer; v_items jsonb;
BEGIN
    PERFORM business.fnc_assert_enterprise_permission(p_tenant_id, p_actor_user_id, p_actor_tenant_user_id, 'fleet.read');
    v_status := CASE p_status WHEN 'disponible' THEN 'available' WHEN 'en_servicio' THEN 'assigned'
        WHEN 'mantenimiento' THEN 'maintenance' WHEN 'inactivo' THEN 'inactive' ELSE NULL END;
    IF p_status IS NOT NULL AND p_status <> '' AND v_status IS NULL THEN
        RAISE EXCEPTION 'invalid vehicle status' USING ERRCODE = 'VT060';
    END IF;
    SELECT count(*) INTO v_total
      FROM business.vehicle v
      LEFT JOIN business.dictionary_value dv ON dv.id = v.vehicle_type_id
     WHERE v.tenant_id = p_tenant_id
       AND (p_status IS NULL OR p_status = '' OR v.operational_status = v_status)
       AND (p_min_capacity IS NULL OR v.passenger_capacity >= p_min_capacity)
       AND (p_search IS NULL OR p_search = '' OR v.plate ILIKE '%' || p_search || '%'
            OR COALESCE(dv.name, '') ILIKE '%' || p_search || '%');
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', q.id, 'placa', q.plate, 'tipo', q.vehicle_type, 'marca', q.brand, 'modelo', q.model,
        'anio_modelo', q.model_year, 'capacidad_pasajeros', q.passenger_capacity,
        'rendimiento_km_gal', q.fuel_efficiency_km_per_gallon, 'costo_por_km', q.cost_per_km_cop,
        'costo_despacho', q.dispatch_cost_cop, 'estado', CASE q.operational_status
            WHEN 'available' THEN 'disponible' WHEN 'assigned' THEN 'en_servicio'
            WHEN 'maintenance' THEN 'mantenimiento' ELSE 'inactivo' END,
        'motivo_estado', q.status_reason, 'fecha_creacion', q.created_at,
        'ubicacion', business.fnc_resolve_vehicle_location(q.tenant_id, q.id)
    ) ORDER BY q.plate), '[]'::jsonb) INTO v_items FROM (
        SELECT v.*, dv.code AS vehicle_type
          FROM business.vehicle v
          LEFT JOIN business.dictionary_value dv ON dv.id = v.vehicle_type_id
         WHERE v.tenant_id = p_tenant_id
           AND (p_status IS NULL OR p_status = '' OR v.operational_status = v_status)
           AND (p_min_capacity IS NULL OR v.passenger_capacity >= p_min_capacity)
           AND (p_search IS NULL OR p_search = '' OR v.plate ILIKE '%' || p_search || '%'
                OR COALESCE(dv.name, '') ILIKE '%' || p_search || '%')
         ORDER BY v.plate
         OFFSET ((greatest(p_page, 1) - 1) * least(greatest(p_limit, 1), 100))
         LIMIT least(greatest(p_limit, 1), 100)
    ) q;
    RETURN jsonb_build_object(
        'elementos', v_items,
        'total', v_total,
        'pagina', greatest(p_page, 1),
        'limite', least(greatest(p_limit, 1), 100)
    );
END;
$$;

CREATE OR REPLACE PROCEDURE business.prc_upsert_enterprise_vehicle(
    p_tenant_id uuid, p_actor_user_id uuid, p_actor_tenant_user_id uuid, p_vehicle jsonb, INOUT p_result jsonb
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, business, device, tracking
AS $$
DECLARE
    v_id uuid;
    v_type_id uuid;
    v_status text;
    v_vehicle business.vehicle%ROWTYPE;
    v_ubicacion jsonb := p_vehicle->'ubicacion';
    v_lat double precision;
    v_lon double precision;
    v_accuracy numeric;
    v_recorded_at timestamptz;
    v_device_id uuid;
    v_batch_id uuid;
    v_tele_result jsonb;
BEGIN
    PERFORM business.fnc_assert_enterprise_permission(p_tenant_id, p_actor_user_id, p_actor_tenant_user_id, 'fleet.write');
    IF NULLIF(trim(p_vehicle->>'placa'), '') IS NULL OR NULLIF(trim(p_vehicle->>'tipo'), '') IS NULL
       OR COALESCE((p_vehicle->>'capacidad_pasajeros')::integer, 0) < 1
       OR COALESCE((p_vehicle->>'costo_por_km')::numeric, -1) < 0
       OR COALESCE((p_vehicle->>'costo_despacho')::numeric, -1) < 0
       OR (p_vehicle ? 'rendimiento_km_gal' AND p_vehicle->>'rendimiento_km_gal' IS NOT NULL
           AND (p_vehicle->>'rendimiento_km_gal')::numeric <= 0) THEN
        RAISE EXCEPTION 'invalid vehicle fields' USING ERRCODE = 'VT060';
    END IF;

    SELECT dv.id INTO v_type_id
      FROM business.dictionary_value dv
      JOIN business.dictionary d ON d.id = dv.dictionary_id
     WHERE d.code = 'vehicle_type' AND dv.is_active
       AND (lower(dv.code) = lower(trim(p_vehicle->>'tipo'))
            OR lower(dv.name) = lower(trim(p_vehicle->>'tipo')))
     LIMIT 1;
    IF v_type_id IS NULL THEN
        RAISE EXCEPTION 'unknown vehicle type' USING ERRCODE = 'VT060';
    END IF;

    v_status := CASE COALESCE(p_vehicle->>'estado', 'disponible')
        WHEN 'disponible' THEN 'available'
        WHEN 'mantenimiento' THEN 'maintenance'
        WHEN 'inactivo' THEN 'inactive'
        ELSE NULL END;
    IF v_status IS NULL THEN
        RAISE EXCEPTION 'invalid vehicle status' USING ERRCODE = 'VT060';
    END IF;

    IF NULLIF(p_vehicle->>'id', '') IS NULL THEN
        INSERT INTO business.vehicle (
            tenant_id, plate, vehicle_type_id, brand, model, model_year, passenger_capacity,
            fuel_efficiency_km_per_gallon, cost_per_km_cop, dispatch_cost_cop, operational_status
        ) VALUES (
            p_tenant_id, upper(trim(p_vehicle->>'placa')), v_type_id,
            NULLIF(trim(p_vehicle->>'marca'), ''), NULLIF(trim(p_vehicle->>'modelo'), ''),
            NULLIF(p_vehicle->>'anio_modelo', '')::integer,
            (p_vehicle->>'capacidad_pasajeros')::integer,
            NULLIF(p_vehicle->>'rendimiento_km_gal', '')::numeric,
            (p_vehicle->>'costo_por_km')::numeric,
            (p_vehicle->>'costo_despacho')::numeric,
            v_status
        ) RETURNING * INTO v_vehicle;
    ELSE
        v_id := (p_vehicle->>'id')::uuid;
        SELECT * INTO v_vehicle
          FROM business.vehicle
         WHERE id = v_id AND tenant_id = p_tenant_id
         FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'vehicle not found' USING ERRCODE = 'VT052';
        END IF;
        IF v_vehicle.operational_status = 'assigned' THEN
            RAISE EXCEPTION 'vehicle has an active assignment' USING ERRCODE = 'VT075';
        END IF;
        UPDATE business.vehicle SET
            plate = upper(trim(p_vehicle->>'placa')),
            vehicle_type_id = v_type_id,
            brand = NULLIF(trim(p_vehicle->>'marca'), ''),
            model = NULLIF(trim(p_vehicle->>'modelo'), ''),
            model_year = NULLIF(p_vehicle->>'anio_modelo', '')::integer,
            passenger_capacity = (p_vehicle->>'capacidad_pasajeros')::integer,
            fuel_efficiency_km_per_gallon = NULLIF(p_vehicle->>'rendimiento_km_gal', '')::numeric,
            cost_per_km_cop = (p_vehicle->>'costo_por_km')::numeric,
            dispatch_cost_cop = (p_vehicle->>'costo_despacho')::numeric,
            operational_status = v_status,
            updated_at = now()
         WHERE id = v_id AND tenant_id = p_tenant_id
         RETURNING * INTO v_vehicle;
    END IF;

    IF v_ubicacion IS NOT NULL AND v_ubicacion <> 'null'::jsonb THEN
        v_lat := COALESCE((v_ubicacion->>'lat')::double precision, (v_ubicacion->>'latitude')::double precision);
        v_lon := COALESCE((v_ubicacion->>'lon')::double precision, (v_ubicacion->>'longitude')::double precision);
        v_accuracy := NULLIF(v_ubicacion->>'accuracy_m', '')::numeric;
        v_recorded_at := COALESCE(NULLIF(v_ubicacion->>'recorded_at', '')::timestamptz, now());
        IF v_lat IS NULL OR v_lat NOT BETWEEN -90 AND 90
           OR v_lon IS NULL OR v_lon NOT BETWEEN -180 AND 180
           OR (v_accuracy IS NOT NULL AND v_accuracy NOT BETWEEN 0 AND 1000)
           OR v_recorded_at > now() + interval '5 minutes'
           OR v_recorded_at < now() - interval '24 hours' THEN
            RAISE EXCEPTION 'invalid vehicle location' USING ERRCODE = 'VT060';
        END IF;

        INSERT INTO business.vehicle_location (
            tenant_id, vehicle_id, latitude, longitude, accuracy_m, recorded_at, updated_at
        ) VALUES (
            p_tenant_id, v_vehicle.id, v_lat, v_lon, v_accuracy, v_recorded_at, now()
        )
        ON CONFLICT (tenant_id, vehicle_id) DO UPDATE SET
            latitude = EXCLUDED.latitude,
            longitude = EXCLUDED.longitude,
            accuracy_m = EXCLUDED.accuracy_m,
            recorded_at = EXCLUDED.recorded_at,
            updated_at = now();

        SELECT vd.device_id INTO v_device_id
          FROM business.vehicle_device vd
          JOIN device.device d ON d.id = vd.device_id AND d.tenant_id = vd.tenant_id AND NOT d.is_blocked
         WHERE vd.tenant_id = p_tenant_id
           AND vd.vehicle_id = v_vehicle.id
           AND vd.unassigned_at IS NULL
         LIMIT 1;
        IF v_device_id IS NOT NULL THEN
            v_batch_id := gen_random_uuid();
            CALL tracking.prc_ingest_telemetry(
                v_device_id,
                v_batch_id,
                jsonb_build_array(jsonb_build_object(
                    'lat', v_lat,
                    'lon', v_lon,
                    'recorded_at', v_recorded_at,
                    'accuracy_m', v_accuracy,
                    'source', 'manual'
                )),
                now(),
                v_tele_result
            );
        END IF;
    END IF;

    SELECT jsonb_build_object(
        'id', v.id, 'placa', v.plate, 'tipo', dv.code, 'marca', v.brand, 'modelo', v.model,
        'anio_modelo', v.model_year, 'capacidad_pasajeros', v.passenger_capacity,
        'rendimiento_km_gal', v.fuel_efficiency_km_per_gallon, 'costo_por_km', v.cost_per_km_cop,
        'costo_despacho', v.dispatch_cost_cop,
        'estado', CASE v.operational_status
            WHEN 'available' THEN 'disponible'
            WHEN 'assigned' THEN 'en_servicio'
            WHEN 'maintenance' THEN 'mantenimiento'
            ELSE 'inactivo' END,
        'motivo_estado', v.status_reason,
        'fecha_creacion', v.created_at,
        'ubicacion', business.fnc_resolve_vehicle_location(v.tenant_id, v.id)
    )
    INTO p_result
    FROM business.vehicle v
    LEFT JOIN business.dictionary_value dv ON dv.id = v.vehicle_type_id
    WHERE v.id = v_vehicle.id;
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'vehicle plate already exists for tenant' USING ERRCODE = 'VT076';
END;
$$;

-- Telemetría del vehículo primero; si no hay, vehicle_location; driver_location solo como último fallback.
CREATE OR REPLACE FUNCTION business.fnc_get_assignment_candidates(
    p_tenant_id uuid, p_actor_user_id uuid, p_tenant_user_id uuid, p_service_request_id uuid
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, business, device, tracking
AS $$
DECLARE v_result jsonb;
BEGIN
    PERFORM business.fnc_assert_enterprise_permission(p_tenant_id, p_actor_user_id, p_tenant_user_id, 'services.read');
    SELECT jsonb_build_object(
        'service_request', jsonb_build_object(
            'id', sr.id, 'status', sr.status, 'origin_address', sr.origin_address,
            'origin_latitude', sr.origin_latitude, 'origin_longitude', sr.origin_longitude,
            'destination_address', sr.destination_address, 'destination_latitude', sr.destination_latitude,
            'destination_longitude', sr.destination_longitude, 'scheduled_at', sr.scheduled_at,
            'passenger_count', sr.passenger_count, 'agreed_fare_cop', sr.agreed_fare_cop
        ),
        'candidates', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'id', v.id, 'plate', v.plate, 'vehicle_type_id', v.vehicle_type_id, 'brand', v.brand,
                'model', v.model, 'model_year', v.model_year, 'passenger_capacity', v.passenger_capacity,
                'operational_status', v.operational_status, 'cost_per_km_cop', v.cost_per_km_cop,
                'dispatch_cost_cop', v.dispatch_cost_cop,
                'fuel_efficiency_km_per_gallon', v.fuel_efficiency_km_per_gallon,
                'driver', jsonb_build_object(
                    'id', d.id, 'full_name', d.full_name, 'phone', d.phone,
                    'license_number', d.license_number, 'license_category', d.license_category,
                    'license_expires_at', d.license_expires_at,
                    'daily_allowance_cop', d.daily_allowance_cop,
                    'operational_status', d.operational_status
                ),
                'current_location', CASE
                    WHEN loc.recorded_at IS NOT NULL THEN jsonb_build_object(
                        'latitude', loc.latitude,
                        'longitude', loc.longitude,
                        'recorded_at', loc.recorded_at,
                        'source', 'vehicle_device'
                    )
                    WHEN vl.recorded_at IS NOT NULL THEN jsonb_build_object(
                        'latitude', vl.latitude,
                        'longitude', vl.longitude,
                        'recorded_at', vl.recorded_at,
                        'source', 'vehicle_location'
                    )
                    WHEN dl.recorded_at IS NOT NULL THEN jsonb_build_object(
                        'latitude', dl.latitude,
                        'longitude', dl.longitude,
                        'recorded_at', dl.recorded_at,
                        'source', 'driver_app'
                    )
                    ELSE NULL
                END
            ) ORDER BY v.cost_per_km_cop, v.dispatch_cost_cop, d.daily_allowance_cop, d.full_name)
            FROM business.vehicle v
            CROSS JOIN business.driver d
            LEFT JOIN business.vehicle_device vd
              ON vd.vehicle_id = v.id AND vd.tenant_id = v.tenant_id AND vd.unassigned_at IS NULL
            LEFT JOIN device.device dev
              ON dev.id = vd.device_id AND dev.tenant_id = v.tenant_id AND NOT dev.is_blocked
            LEFT JOIN LATERAL (
                SELECT ST_Y(pos.geom)::double precision AS latitude,
                       ST_X(pos.geom)::double precision AS longitude,
                       pos.recorded_at
                  FROM tracking.position pos
                 WHERE pos.tenant_id = v.tenant_id
                   AND pos.device_id = dev.id
                 ORDER BY pos.recorded_at DESC
                 LIMIT 1
            ) loc ON true
            LEFT JOIN business.vehicle_location vl
              ON vl.tenant_id = v.tenant_id AND vl.vehicle_id = v.id
            LEFT JOIN business.driver_location dl
              ON dl.tenant_id = d.tenant_id AND dl.driver_id = d.id
             AND dl.recorded_at >= now() - interval '10 minutes'
             AND (dl.accuracy_m IS NULL OR dl.accuracy_m <= 100)
            WHERE v.tenant_id = sr.tenant_id AND d.tenant_id = sr.tenant_id
              AND v.is_active AND v.operational_status = 'available'
              AND v.passenger_capacity >= sr.passenger_count
              AND d.is_active AND d.operational_status = 'available'
              AND NOT EXISTS (
                    SELECT 1 FROM business.driver_availability da
                     WHERE da.tenant_id = d.tenant_id AND da.driver_id = d.id
                       AND da.starts_at <= sr.scheduled_at AND da.ends_at > sr.scheduled_at
                       AND da.availability_status IN ('unavailable', 'rest')
              )
              AND NOT EXISTS (
                    SELECT 1 FROM business.service_assignment a
                    JOIN business.service_execution e
                      ON e.service_assignment_id = a.id AND e.tenant_id = a.tenant_id
                     WHERE a.tenant_id = v.tenant_id AND a.vehicle_id = v.id
                       AND a.status = 'confirmed' AND e.status = 'in_progress'
              )
              AND NOT EXISTS (
                    SELECT 1 FROM business.service_assignment a
                    JOIN business.service_execution e
                      ON e.service_assignment_id = a.id AND e.tenant_id = a.tenant_id
                     WHERE a.tenant_id = d.tenant_id AND a.driver_id = d.id
                       AND a.status = 'confirmed' AND e.status = 'in_progress'
              )
        ), '[]'::jsonb)
    ) INTO v_result
    FROM business.service_request sr
    WHERE sr.id = p_service_request_id
      AND sr.tenant_id = p_tenant_id
      AND sr.status = 'pending';
    IF v_result IS NULL THEN
        IF EXISTS (
            SELECT 1 FROM business.service_request sr
             WHERE sr.id = p_service_request_id AND sr.tenant_id = p_tenant_id
        ) THEN
            RAISE EXCEPTION 'service request is not pending' USING ERRCODE = 'VT073';
        END IF;
        RAISE EXCEPTION 'service request not found' USING ERRCODE = 'P0002';
    END IF;
    RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION business.fnc_resolve_vehicle_location(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON PROCEDURE business.prc_assign_enterprise_driver_vehicle(uuid, uuid, uuid, uuid, uuid, jsonb) FROM PUBLIC;
REVOKE ALL ON PROCEDURE business.prc_unassign_enterprise_driver_vehicle(uuid, uuid, uuid, uuid, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION business.fnc_list_enterprise_vehicles(uuid, uuid, uuid, text, integer, text, integer, integer) FROM PUBLIC;
REVOKE ALL ON PROCEDURE business.prc_upsert_enterprise_vehicle(uuid, uuid, uuid, jsonb, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION business.fnc_get_assignment_candidates(uuid, uuid, uuid, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION business.fnc_resolve_vehicle_location(uuid, uuid) TO postgres;
GRANT EXECUTE ON PROCEDURE business.prc_assign_enterprise_driver_vehicle(uuid, uuid, uuid, uuid, uuid, jsonb) TO postgres;
GRANT EXECUTE ON PROCEDURE business.prc_unassign_enterprise_driver_vehicle(uuid, uuid, uuid, uuid, jsonb) TO postgres;
GRANT EXECUTE ON FUNCTION business.fnc_list_enterprise_vehicles(uuid, uuid, uuid, text, integer, text, integer, integer) TO postgres;
GRANT EXECUTE ON PROCEDURE business.prc_upsert_enterprise_vehicle(uuid, uuid, uuid, jsonb, jsonb) TO postgres;
GRANT EXECUTE ON FUNCTION business.fnc_get_assignment_candidates(uuid, uuid, uuid, uuid) TO postgres;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'vehitrack_app') THEN
        GRANT EXECUTE ON FUNCTION business.fnc_resolve_vehicle_location(uuid, uuid) TO vehitrack_app;
        GRANT EXECUTE ON PROCEDURE business.prc_assign_enterprise_driver_vehicle(uuid, uuid, uuid, uuid, uuid, jsonb) TO vehitrack_app;
        GRANT EXECUTE ON PROCEDURE business.prc_unassign_enterprise_driver_vehicle(uuid, uuid, uuid, uuid, jsonb) TO vehitrack_app;
        GRANT EXECUTE ON FUNCTION business.fnc_list_enterprise_vehicles(uuid, uuid, uuid, text, integer, text, integer, integer) TO vehitrack_app;
        GRANT EXECUTE ON PROCEDURE business.prc_upsert_enterprise_vehicle(uuid, uuid, uuid, jsonb, jsonb) TO vehitrack_app;
        GRANT EXECUTE ON FUNCTION business.fnc_get_assignment_candidates(uuid, uuid, uuid, uuid) TO vehitrack_app;
    END IF;
END;
$$;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_indexes
         WHERE schemaname = 'business'
           AND indexname = 'driver_vehicle_active_driver_uidx'
    ) THEN
        RAISE EXCEPTION 'missing driver_vehicle_active_driver_uidx';
    END IF;
    IF to_regclass('business.vehicle_location') IS NULL THEN
        RAISE EXCEPTION 'missing business.vehicle_location';
    END IF;
END;
$$;

COMMIT;
