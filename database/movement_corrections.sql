CREATE TABLE inventory_private.movement_corrections_v1(id uuid PRIMARY KEY,table_name text NOT NULL,movement_id uuid NOT NULL,old_quantity numeric NOT NULL,new_quantity numeric NOT NULL,reason text NOT NULL,actor_id uuid NOT NULL,actor_name text NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),before_record jsonb NOT NULL);
ALTER TABLE inventory_private.movement_corrections_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON inventory_private.movement_corrections_v1 FROM PUBLIC,anon,authenticated;
CREATE FUNCTION inventory_private.correct_movement_v1(p_action text,p_table text,p_id uuid,p_quantity numeric DEFAULT NULL,p_token text DEFAULT NULL,p_request_id uuid DEFAULT NULL,p_reason text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE row_data jsonb; original jsonb; prior inventory_private.movement_corrections_v1%ROWTYPE; stock_id uuid; stock_qty numeric; delta numeric; old_qty numeric; history jsonb; actor text;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role()='admin',false)=false THEN RAISE EXCEPTION 'تصحيح العمليات متاح للمدير فقط' USING ERRCODE='42501';END IF;
 IF p_table IS NULL OR p_table NOT IN ('stock_issues','stock_receipts') OR p_id IS NULL THEN RAISE EXCEPTION 'عملية غير صالحة' USING ERRCODE='22023';END IF;
 EXECUTE format('SELECT to_jsonb(x) FROM public.%I x WHERE id=$1',p_table) INTO original USING p_id;
 IF original IS NULL THEN RAISE EXCEPTION 'العملية غير موجودة' USING ERRCODE='22023';END IF;
 IF p_action='get' THEN
 SELECT COALESCE(jsonb_agg(to_jsonb(x) ORDER BY created_at DESC),'[]') INTO history FROM (SELECT old_quantity,new_quantity,reason,actor_name,created_at FROM inventory_private.movement_corrections_v1 WHERE table_name=p_table AND movement_id=p_id ORDER BY created_at DESC LIMIT 10)x;
 RETURN jsonb_build_object('record',original,'token',md5(original::text),'product',(SELECT to_jsonb(p) FROM public.products p WHERE id=(original->>'product_id')::uuid),'stock',(SELECT quantity FROM public.stock WHERE product_id=(original->>'product_id')::uuid AND warehouse_id=(original->>'warehouse_id')::uuid),'history',history);
 END IF;
 IF p_action IS DISTINCT FROM 'save' OR p_request_id IS NULL OR p_quantity IS NULL OR p_quantity<0 OR p_quantity::text IN ('NaN','Infinity','-Infinity') OR nullif(btrim(p_reason),'') IS NULL THEN RAISE EXCEPTION 'الكمية الصحيحة وسبب التصحيح مطلوبان' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,4));
 PERFORM 1 FROM public.products WHERE id=(original->>'product_id')::uuid FOR SHARE;
 SELECT id,quantity INTO stock_id,stock_qty FROM public.stock WHERE product_id=(original->>'product_id')::uuid AND warehouse_id=(original->>'warehouse_id')::uuid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'سجل المخزون غير موجود' USING ERRCODE='22023';END IF;
 EXECUTE format('SELECT to_jsonb(x) FROM public.%I x WHERE id=$1 FOR UPDATE',p_table) INTO row_data USING p_id;
 IF row_data IS NULL OR row_data->>'product_id' IS DISTINCT FROM original->>'product_id' OR row_data->>'warehouse_id' IS DISTINCT FROM original->>'warehouse_id' THEN RAISE EXCEPTION 'تغيرت العملية. أعد فتحها' USING ERRCODE='40001';END IF;
 SELECT * INTO prior FROM inventory_private.movement_corrections_v1 WHERE id=p_request_id;
 IF FOUND THEN
 IF prior.actor_id<>auth.uid() OR prior.table_name<>p_table OR prior.movement_id<>p_id OR prior.new_quantity<>p_quantity OR prior.reason<>btrim(p_reason) OR (row_data->>'quantity')::numeric<>p_quantity THEN RAISE EXCEPTION 'تغير طلب التصحيح. أعد فتح العملية' USING ERRCODE='40001';END IF;
 RETURN jsonb_build_object('success',true,'replayed',true,'remaining',stock_qty);
 END IF;
 IF p_token IS DISTINCT FROM md5(row_data::text) THEN RAISE EXCEPTION 'عدّل مستخدم آخر العملية أو استُعيدت نسخة. أعد فتحها' USING ERRCODE='40001';END IF;
 old_qty:=(row_data->>'quantity')::numeric;
 delta:=(p_quantity-old_qty)*CASE WHEN p_table='stock_receipts' THEN 1 ELSE -1 END;
 IF stock_qty+delta<0 THEN RAISE EXCEPTION 'التصحيح سيجعل المخزون سالبًا. الرصيد الحالي % والفارق %',stock_qty,delta USING ERRCODE='22023';END IF;
 UPDATE public.stock SET quantity=quantity+delta,updated_at=clock_timestamp() WHERE id=stock_id;
 EXECUTE format('UPDATE public.%I SET quantity=$1 WHERE id=$2',p_table) USING p_quantity,p_id;
 SELECT COALESCE(NULLIF(full_name,''),'مدير') INTO actor FROM public.user_roles WHERE user_id=auth.uid();
 INSERT INTO inventory_private.movement_corrections_v1(id,table_name,movement_id,old_quantity,new_quantity,reason,actor_id,actor_name,before_record) VALUES(p_request_id,p_table,p_id,old_qty,p_quantity,btrim(p_reason),auth.uid(),actor,row_data);
 RETURN jsonb_build_object('success',true,'replayed',false,'remaining',stock_qty+delta);
END $$;
CREATE FUNCTION public.correct_movement_v1(p_action text,p_table text,p_id uuid,p_quantity numeric DEFAULT NULL,p_token text DEFAULT NULL,p_request_id uuid DEFAULT NULL,p_reason text DEFAULT NULL) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.correct_movement_v1(p_action,p_table,p_id,p_quantity,p_token,p_request_id,p_reason) $$;
REVOKE ALL ON FUNCTION inventory_private.correct_movement_v1(text,text,uuid,numeric,text,uuid,text),public.correct_movement_v1(text,text,uuid,numeric,text,uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION inventory_private.correct_movement_v1(text,text,uuid,numeric,text,uuid,text),public.correct_movement_v1(text,text,uuid,numeric,text,uuid,text) TO authenticated;
NOTIFY pgrst,'reload schema';
