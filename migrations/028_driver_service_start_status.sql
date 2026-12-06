BEGIN;
-- 028 · Iniciar en app Driver: started_at solo al POST /start;
-- estado en_curso prioriza started_at sobre programado futuro.

CREATE OR REPLACE PROCEDURE business.prc_confirm_enterprise_assignment(IN p_tenant_id uuid, IN p_actor_user_id uuid, IN p_actor_tenant_user_id uuid, IN p_request_id uuid, IN p_vehicle_id uuid, IN p_driver_id uuid, IN p_empty_km numeric, IN p_service_km numeric, IN p_estimated_duration_s numeric, IN p_reason text, INOUT p_result jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'business'
AS $procedure$
DECLARE
    v_request business.service_request%ROWTYPE;
    v_vehicle business.vehicle%ROWTYPE;
    v_driver business.driver%ROWTYPE;
    v_assignment_id uuid;
    v_execution_id uuid;
    v_cost numeric(14,2);
    v_margin numeric(14,2);
    v_driver_days integer;
    v_cost_breakdown jsonb;
BEGIN
    PERFORM business.fnc_assert_enterprise_permission(p_tenant_id,p_actor_user_id,p_actor_tenant_user_id,'services.assign');
    IF p_empty_km IS NULL OR p_empty_km<0 OR p_service_km IS NULL OR p_service_km<=0 OR
       p_estimated_duration_s IS NULL OR p_estimated_duration_s<=0 THEN
        RAISE EXCEPTION 'invalid server route estimate' USING ERRCODE='VT060';
    END IF;
    SELECT * INTO v_request FROM business.service_request
      WHERE id=p_request_id AND tenant_id=p_tenant_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'service request not found' USING ERRCODE='VT052'; END IF;
    IF v_request.status<>'pending' THEN RAISE EXCEPTION 'service request is not pending' USING ERRCODE='VT075'; END IF;
    SELECT * INTO v_vehicle FROM business.vehicle WHERE id=p_vehicle_id AND tenant_id=p_tenant_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'vehicle not found' USING ERRCODE='VT052'; END IF;
    SELECT * INTO v_driver FROM business.driver WHERE id=p_driver_id AND tenant_id=p_tenant_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'driver not found' USING ERRCODE='VT052'; END IF;
    IF NOT v_vehicle.is_active OR v_vehicle.operational_status<>'available' OR
       v_vehicle.passenger_capacity<v_request.passenger_count OR v_vehicle.cost_per_km_cop<=0 OR
       NOT v_driver.is_active OR v_driver.operational_status<>'available' OR
       NULLIF(trim(v_driver.license_number),'') IS NULL OR NULLIF(trim(v_driver.license_category),'') IS NULL OR
       v_driver.license_expires_at IS NULL OR v_driver.license_expires_at<v_request.scheduled_at::date THEN
        RAISE EXCEPTION 'vehicle or driver is not eligible for this request' USING ERRCODE='VT075';
    END IF;
    IF EXISTS(SELECT 1 FROM business.driver_availability da WHERE da.tenant_id=p_tenant_id AND da.driver_id=p_driver_id
        AND da.starts_at<=v_request.scheduled_at AND da.ends_at>v_request.scheduled_at
        AND da.availability_status IN ('unavailable','rest')) THEN
        RAISE EXCEPTION 'driver is unavailable at request time' USING ERRCODE='VT075';
    END IF;
    v_driver_days := greatest(1,ceil(p_estimated_duration_s/86400.0)::integer);
    v_cost := round((p_empty_km+p_service_km)*v_vehicle.cost_per_km_cop + v_vehicle.dispatch_cost_cop +
        v_driver.daily_allowance_cop*v_driver_days,2);
    v_margin := round(v_request.agreed_fare_cop-v_cost,2);
    v_cost_breakdown := jsonb_build_object(
        'costo_por_km_cop',v_vehicle.cost_per_km_cop,
        'km_vacios',p_empty_km,'km_servicio',p_service_km,
        'costo_kilometraje_cop',round((p_empty_km+p_service_km)*v_vehicle.cost_per_km_cop,2),
        'costo_despacho_cop',v_vehicle.dispatch_cost_cop,
        'viatico_diario_cop',v_driver.daily_allowance_cop,'dias_viatico',v_driver_days,
        'viatico_total_cop',v_driver.daily_allowance_cop*v_driver_days,
        'nota','Peajes y otros costos variables no se estiman si no tienen tarifa configurada.'
    );
    INSERT INTO business.service_assignment(tenant_id,service_request_id,vehicle_id,driver_id,
        estimated_empty_km,estimated_service_km,estimated_cost_cop,estimated_margin_cop,
        criteria_explanation,cost_breakdown,status,confirmed_at)
    VALUES(p_tenant_id,p_request_id,p_vehicle_id,p_driver_id,p_empty_km,p_service_km,v_cost,v_margin,
        NULLIF(trim(p_reason),''),v_cost_breakdown,'confirmed',now()) RETURNING id INTO v_assignment_id;
    INSERT INTO business.service_execution(tenant_id,service_assignment_id,started_at,registered_income_cop,status,notes)
    VALUES(p_tenant_id,v_assignment_id,NULL,v_request.agreed_fare_cop,'in_progress',NULLIF(trim(p_reason),''))
    RETURNING id INTO v_execution_id;
    INSERT INTO business.service_trip(tenant_id,service_execution_id,distance_km)
    VALUES(p_tenant_id,v_execution_id,NULL);
    UPDATE business.vehicle SET operational_status='assigned',updated_at=now() WHERE id=p_vehicle_id AND tenant_id=p_tenant_id;
    UPDATE business.driver SET operational_status='assigned',updated_at=now() WHERE id=p_driver_id AND tenant_id=p_tenant_id;
    UPDATE business.service_request SET status='assigned',updated_at=now() WHERE id=p_request_id AND tenant_id=p_tenant_id;
    p_result := jsonb_build_object('asignacion_id',v_assignment_id,'estado','confirmada','costo_estimado',v_cost,
        'estado_vehiculo','en_servicio','estado_conductor','asignado','recorrido_id',v_execution_id,
        'detalle_costos',v_cost_breakdown);
END;
$procedure$;

CREATE OR REPLACE FUNCTION business.fnc_driver_me_services(p_tenant_id uuid, p_actor_user_id uuid, p_actor_tenant_user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'business', 'tracking'
AS $function$
DECLARE v_driver_id uuid; v_items jsonb;
BEGIN
    v_driver_id := business.fnc_assert_driver_identity(p_tenant_id,p_actor_user_id,p_actor_tenant_user_id);
    SELECT COALESCE(jsonb_agg(q.item ORDER BY q.scheduled_at DESC),'[]'::jsonb) INTO v_items
    FROM (
        SELECT sr.scheduled_at,
            jsonb_build_object(
                'id',sr.id,
                'codigo','SOL-'||to_char(sr.created_at,'YYYY')||'-'||upper(substr(replace(sr.id::text,'-',''),1,8)),
                'tipo','traslado','estado',CASE
                    WHEN sr.status='cancelled' OR a.status='cancelled' OR e.status='cancelled' THEN 'cancelado'
                    WHEN sr.status='completed' OR e.status='completed' THEN 'finalizado'
                    WHEN e.status='in_progress' AND e.ended_at IS NULL AND e.started_at IS NOT NULL THEN 'en_curso'
                    WHEN sr.scheduled_at>now() THEN 'programado'
                    WHEN e.status='in_progress' AND e.ended_at IS NULL THEN 'en_curso'
                    ELSE 'asignado' END,
                'origen_direccion',sr.origin_address,'destino_direccion',sr.destination_address,
                'programado_en',sr.scheduled_at,
                'iniciado_en',e.started_at,
                'pasajeros',sr.passenger_count,'placa',v.plate,
                'vehiculo_etiqueta',COALESCE(NULLIF(trim(concat_ws(' ',v.brand,v.model)),''),vdv.name,v.plate),
                'empresa',COALESCE(NULLIF(c.name,''),NULLIF(sr.customer_name,''),
                    NULLIF(cp.trade_name,''),NULLIF(cp.legal_name,''),t.name),
                'contacto_nombre',cc.name,'contacto_telefono',cc.phone,'contacto_email',cc.email,
                'instrucciones',sr.notes,'notas',e.notes,
                'origen',CASE WHEN sr.origin_latitude IS NULL OR sr.origin_longitude IS NULL THEN NULL
                    ELSE jsonb_build_object('lat',sr.origin_latitude,'lon',sr.origin_longitude) END,
                'destino',CASE WHEN sr.destination_latitude IS NULL OR sr.destination_longitude IS NULL THEN NULL
                    ELSE jsonb_build_object('lat',sr.destination_latitude,'lon',sr.destination_longitude) END,
                'distancia_km',COALESCE(e.actual_distance_km,gps.actual_km,a.estimated_service_km),
                'velocidad_promedio_kmh',gps.avg_speed_kmh
            ) AS item
        FROM business.service_assignment a
        JOIN business.service_request sr ON sr.id=a.service_request_id AND sr.tenant_id=a.tenant_id
        LEFT JOIN business.service_execution e ON e.service_assignment_id=a.id AND e.tenant_id=a.tenant_id
        JOIN business.vehicle v ON v.id=a.vehicle_id AND v.tenant_id=a.tenant_id
        LEFT JOIN business.dictionary_value vdv ON vdv.id=v.vehicle_type_id
        JOIN public.tenant t ON t.id=a.tenant_id
        LEFT JOIN business.company_profile cp ON cp.tenant_id=a.tenant_id
        LEFT JOIN business.customer c ON c.id=sr.customer_id AND c.tenant_id=sr.tenant_id
        LEFT JOIN LATERAL (
            SELECT cc0.name,cc0.phone,cc0.email FROM business.customer_contact cc0
            WHERE cc0.tenant_id=sr.tenant_id AND cc0.customer_id=sr.customer_id
            ORDER BY cc0.id LIMIT 1
        ) cc ON true
        LEFT JOIN LATERAL (
            SELECT SUM(COALESCE(st.distance_km,tr.distance_m/1000.0)) AS actual_km,
                   AVG(tr.avg_speed_kmh) AS avg_speed_kmh
            FROM business.service_trip st
            LEFT JOIN tracking.trip tr ON tr.id=st.trip_id AND tr.tenant_id=st.tenant_id
            WHERE st.service_execution_id=e.id AND st.tenant_id=a.tenant_id
        ) gps ON true
        WHERE a.tenant_id=p_tenant_id AND a.driver_id=v_driver_id AND a.status IN ('confirmed','cancelled')
    ) q;
    RETURN jsonb_build_object('elementos',v_items);
END;
$function$;

UPDATE business.service_execution e
   SET started_at = NULL, updated_at = now()
  FROM business.service_assignment a
  JOIN business.service_request sr ON sr.id = a.service_request_id AND sr.tenant_id = a.tenant_id
 WHERE e.service_assignment_id = a.id
   AND e.tenant_id = a.tenant_id
   AND e.status = 'in_progress'
   AND e.ended_at IS NULL
   AND e.started_at IS NOT NULL
   AND sr.scheduled_at > now()
   AND a.status = 'confirmed';

REVOKE ALL ON PROCEDURE business.prc_confirm_enterprise_assignment(
    uuid,uuid,uuid,uuid,uuid,uuid,numeric,numeric,numeric,text,jsonb) FROM PUBLIC;
GRANT EXECUTE ON PROCEDURE business.prc_confirm_enterprise_assignment(
    uuid,uuid,uuid,uuid,uuid,uuid,numeric,numeric,numeric,text,jsonb) TO postgres;

REVOKE ALL ON FUNCTION business.fnc_driver_me_services(uuid,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION business.fnc_driver_me_services(uuid,uuid,uuid) TO postgres;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'vehitrack_app') THEN
        GRANT EXECUTE ON PROCEDURE business.prc_confirm_enterprise_assignment(
            uuid,uuid,uuid,uuid,uuid,uuid,numeric,numeric,numeric,text,jsonb) TO vehitrack_app;
        GRANT EXECUTE ON FUNCTION business.fnc_driver_me_services(uuid,uuid,uuid) TO vehitrack_app;
    END IF;
END $$;

COMMIT;
