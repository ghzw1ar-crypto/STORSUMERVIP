CREATE UNIQUE INDEX products_normalized_name_unique ON public.products ((lower(regexp_replace(btrim(name),'\s+',' ','g'))));
CREATE OR REPLACE FUNCTION inventory_private.receive_inventory_v1(p_request_id uuid, p_warehouse_id uuid, p_name text, p_barcode text, p_unit text, p_category text, p_quantity numeric, p_price numeric, p_min_stock numeric, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_uid uuid := auth.uid();
 v_payload jsonb;
 v_existing public.stock_receipts%ROWTYPE;
 v_product uuid;
 v_remaining numeric;
 v_created timestamptz;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role() IN ('admin','warehouse'), false)=false THEN RAISE EXCEPTION 'ليس لديك صلاحية تنفيذ هذه العملية' USING ERRCODE='42501'; END IF;

 IF v_uid IS NULL OR NOT EXISTS (
   SELECT 1 FROM public.user_roles WHERE user_id=v_uid AND active AND role IN ('admin','warehouse')
 ) THEN RAISE EXCEPTION 'غير مصرح بالاستلام' USING ERRCODE='42501'; END IF;
 IF p_request_id IS NULL OR p_warehouse_id IS NULL
   OR nullif(btrim(p_name),'') IS NULL OR nullif(btrim(p_unit),'') IS NULL
   OR p_barcode IS NULL OR p_barcode !~ '^[0-9]{8,14}$'
   OR p_quantity IS NULL OR p_quantity <= 0 OR p_quantity::text IN ('NaN','Infinity','-Infinity')
   OR p_price IS NULL OR p_price < 0 OR p_price::text IN ('NaN','Infinity','-Infinity')
   OR p_min_stock IS NULL OR p_min_stock < 0 OR p_min_stock::text IN ('NaN','Infinity','-Infinity')
 THEN RAISE EXCEPTION 'بيانات الاستلام غير صحيحة' USING ERRCODE='22023'; END IF;
 v_payload := jsonb_build_object('warehouse',p_warehouse_id,'name',p_name,'barcode',p_barcode,
   'unit',p_unit,'category',p_category,'quantity',p_quantity,'price',p_price,'min_stock',p_min_stock,'note',p_note);
 -- Serialize retries of the same request before any product/stock modification.
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text, 0));
 SELECT * INTO v_existing FROM public.stock_receipts WHERE id=p_request_id;
 IF FOUND THEN
   IF v_existing.received_by IS DISTINCT FROM v_uid OR v_existing.request_payload IS DISTINCT FROM v_payload THEN
     RAISE EXCEPTION 'رقم العملية مستخدم لبيانات مختلفة' USING ERRCODE='22023';
   END IF;
   RETURN jsonb_build_object('success',true,'replayed',true,'receipt_id',v_existing.id,
     'product_id',v_existing.product_id,'created_at',v_existing.created_at);
 END IF;
 SELECT id INTO v_product FROM public.products WHERE barcode=p_barcode FOR UPDATE;
 IF FOUND THEN
   IF NOT EXISTS(SELECT 1 FROM public.products WHERE id=v_product AND active) THEN
    RAISE EXCEPTION 'هذا الصنف معطل. فعّله من إدارة الأصناف قبل الاستلام' USING ERRCODE='22023';
   END IF;
   UPDATE public.products SET unit_price=p_price WHERE id=v_product;
 ELSE
   IF EXISTS(SELECT 1 FROM public.products WHERE lower(regexp_replace(btrim(name),'\s+',' ','g'))=lower(regexp_replace(btrim(p_name),'\s+',' ','g'))) THEN
    RAISE EXCEPTION 'اسم الصنف موجود مسبقًا. استخدم الباركود القديم لإضافة الكمية إلى الصنف الموجود' USING ERRCODE='23505';
   END IF;
   INSERT INTO public.products(name,barcode,unit,category,min_stock,unit_price,active)
   VALUES(btrim(p_name),p_barcode,p_unit,p_category,p_min_stock,p_price,true)
   ON CONFLICT(barcode) DO UPDATE SET unit_price=EXCLUDED.unit_price
   RETURNING id INTO v_product;
 END IF;
 -- The database locks the conflicting stock row and increments its latest value.
 INSERT INTO public.stock(warehouse_id,product_id,quantity,updated_at)
 VALUES(p_warehouse_id,v_product,p_quantity,now())
 ON CONFLICT(warehouse_id,product_id) DO UPDATE
 SET quantity=public.stock.quantity+EXCLUDED.quantity,updated_at=now()
 RETURNING quantity INTO v_remaining;
 INSERT INTO public.stock_receipts(id,warehouse_id,product_id,quantity,received_by,note,unit_price_snapshot,request_payload)
 VALUES(p_request_id,p_warehouse_id,v_product,p_quantity,v_uid,p_note,p_price,v_payload)
 RETURNING created_at INTO v_created;
 RETURN jsonb_build_object('success',true,'replayed',false,'receipt_id',p_request_id,
   'product_id',v_product,'product_name',(SELECT name FROM public.products WHERE id=v_product),'unit',(SELECT unit FROM public.products WHERE id=v_product),'remaining',v_remaining,'created_at',v_created);
END;
$function$
;
NOTIFY pgrst,'reload schema';
