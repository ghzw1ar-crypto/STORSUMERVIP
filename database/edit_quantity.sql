CREATE FUNCTION inventory_private.edit_product_add_stock_v1(p_request_id uuid,p_product_id uuid,p_warehouse_id uuid,p_name text,p_barcode text,p_unit text,p_category text,p_price numeric,p_min_stock numeric,p_quantity numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE payload jsonb; previous public.stock_receipts%ROWTYPE; remaining numeric; updated_id uuid;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role()='admin',false)=false THEN RAISE EXCEPTION 'تعديل الأصناف متاح للمدير فقط' USING ERRCODE='42501'; END IF;
 IF p_request_id IS NULL OR p_product_id IS NULL OR p_warehouse_id IS NULL OR nullif(btrim(p_name),'') IS NULL OR nullif(btrim(p_unit),'') IS NULL
 OR p_barcode IS NULL OR p_barcode !~ '^[0-9]{8,14}$' OR p_quantity IS NULL OR p_quantity<=0 OR p_quantity::text IN ('NaN','Infinity','-Infinity')
 OR p_price IS NULL OR p_price<0 OR p_price::text IN ('NaN','Infinity','-Infinity')
 OR p_min_stock IS NULL OR p_min_stock<0 OR p_min_stock::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'بيانات التعديل أو الكمية غير صحيحة' USING ERRCODE='22023'; END IF;
 payload:=jsonb_build_object('kind','product_edit','product_id',p_product_id,'warehouse_id',p_warehouse_id,'name',p_name,'barcode',p_barcode,'unit',p_unit,'category',p_category,'price',p_price,'min_stock',p_min_stock,'quantity',p_quantity);
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,0));
 SELECT * INTO previous FROM public.stock_receipts WHERE id=p_request_id;
 IF FOUND THEN
 IF previous.received_by IS DISTINCT FROM auth.uid() OR previous.request_payload IS DISTINCT FROM payload THEN RAISE EXCEPTION 'رقم الطلب مستخدم لبيانات مختلفة' USING ERRCODE='22023'; END IF;
 RETURN jsonb_build_object('success',true,'replayed',true);
 END IF;
 UPDATE public.products SET name=p_name,barcode=p_barcode,unit=p_unit,category=p_category,unit_price=p_price,min_stock=p_min_stock WHERE id=p_product_id RETURNING id INTO updated_id;
 IF updated_id IS NULL THEN RAISE EXCEPTION 'الصنف غير موجود' USING ERRCODE='22023'; END IF;
 INSERT INTO public.stock(warehouse_id,product_id,quantity,updated_at) VALUES(p_warehouse_id,p_product_id,p_quantity,clock_timestamp())
 ON CONFLICT(warehouse_id,product_id) DO UPDATE SET quantity=public.stock.quantity+EXCLUDED.quantity,updated_at=clock_timestamp() RETURNING quantity INTO remaining;
 INSERT INTO public.stock_receipts(id,warehouse_id,product_id,quantity,received_by,note,unit_price_snapshot,request_payload)
 VALUES(p_request_id,p_warehouse_id,p_product_id,p_quantity,auth.uid(),'إضافة كمية من تعديل الصنف',p_price,payload);
 RETURN jsonb_build_object('success',true,'replayed',false,'remaining',remaining);
END $$;
CREATE FUNCTION public.edit_product_add_stock_v1(p_request_id uuid,p_product_id uuid,p_warehouse_id uuid,p_name text,p_barcode text,p_unit text,p_category text,p_price numeric,p_min_stock numeric,p_quantity numeric)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.edit_product_add_stock_v1(p_request_id,p_product_id,p_warehouse_id,p_name,p_barcode,p_unit,p_category,p_price,p_min_stock,p_quantity) $$;
REVOKE ALL ON FUNCTION inventory_private.edit_product_add_stock_v1(uuid,uuid,uuid,text,text,text,text,numeric,numeric,numeric),public.edit_product_add_stock_v1(uuid,uuid,uuid,text,text,text,text,numeric,numeric,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION inventory_private.edit_product_add_stock_v1(uuid,uuid,uuid,text,text,text,text,numeric,numeric,numeric),public.edit_product_add_stock_v1(uuid,uuid,uuid,text,text,text,text,numeric,numeric,numeric) TO authenticated;
NOTIFY pgrst,'reload schema';
