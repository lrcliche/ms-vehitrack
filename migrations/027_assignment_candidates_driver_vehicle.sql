BEGIN;

-- 027 · candidatos de asignación solo con pareja activa en driver_vehicle.
-- Evita el CROSS JOIN vehículo×conductor que duplicaba alternativas y
-- multiplicaba llamadas OSRM. Un conductor con un vehículo activo = una fila.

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
            JOIN business.driver_vehicle dvh
              ON dvh.vehicle_id = v.id
             AND dvh.tenant_id = v.tenant_id
             AND dvh.unassigned_at IS NULL
            JOIN business.driver d
              ON d.id = dvh.driver_id
             AND d.tenant_id = v.tenant_id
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
            WHERE v.tenant_id = sr.tenant_id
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

REVOKE ALL ON FUNCTION business.fnc_get_assignment_candidates(uuid, uuid, uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION business.fnc_get_assignment_candidates(uuid, uuid, uuid, uuid) TO postgres;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'vehitrack_app') THEN
        GRANT EXECUTE ON FUNCTION business.fnc_get_assignment_candidates(uuid, uuid, uuid, uuid) TO vehitrack_app;
    END IF;
END;
$$;

COMMIT;
