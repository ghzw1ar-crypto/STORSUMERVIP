ALTER TABLE public.products
 ALTER COLUMN unit_price TYPE numeric,
 ADD COLUMN package_type text,
 ADD COLUMN package_size numeric,
 ADD CONSTRAINT products_package_valid CHECK (
   (package_type IS NULL AND package_size IS NULL) OR
   (package_type IS NOT NULL AND package_size IS NOT NULL AND package_size>0 AND package_size<=1000000
    AND ((package_type='كرتون' AND unit='حبة' AND package_size=trunc(package_size))
     OR (package_type='كيس' AND unit='كيلو')))
 );
ALTER TABLE public.stock_receipts ADD COLUMN unit_snapshot text, ADD COLUMN stock_quantity_factor numeric,
 ADD COLUMN package_receipt jsonb;
ALTER TABLE public.stock_issues ADD COLUMN unit_snapshot text, ADD COLUMN stock_quantity_factor numeric,
 ADD COLUMN unit_price_exact numeric;

CREATE FUNCTION inventory_private.capture_movement_unit_v1()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE unit_name text; current_price numeric;
BEGIN
 SELECT p.unit,p.unit_price INTO unit_name,current_price FROM public.products p WHERE p.id=NEW.product_id;
 NEW.unit_snapshot:=COALESCE(NEW.unit_snapshot,unit_name);
 IF TG_TABLE_NAME='stock_issues' THEN NEW.unit_price_exact:=current_price; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER capture_movement_unit_v1 BEFORE INSERT ON public.stock_receipts
FOR EACH ROW EXECUTE FUNCTION inventory_private.capture_movement_unit_v1();
CREATE TRIGGER capture_movement_unit_v1 BEFORE INSERT ON public.stock_issues
FOR EACH ROW EXECUTE FUNCTION inventory_private.capture_movement_unit_v1();
REVOKE ALL ON FUNCTION inventory_private.capture_movement_unit_v1() FROM PUBLIC,anon,authenticated;

CREATE FUNCTION inventory_private.configure_product_package_v1(
 p_product_id uuid,p_package_type text,p_package_size numeric,p_token text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE item public.products%ROWTYPE; base_unit text; factor numeric; balances jsonb; state text;
BEGIN
 IF auth.uid() IS NULL OR NOT COALESCE(inventory_private.active_role()='admin',false) THEN
  RAISE EXCEPTION 'إعداد العبوة متاح للمدير فقط' USING ERRCODE='42501';
 END IF;
 IF p_package_type IS NULL OR p_package_type NOT IN ('كرتون','كيس') OR p_package_size IS NULL
  OR p_package_size<=0 OR p_package_size>1000000 OR (p_package_type='كرتون' AND p_package_size<>trunc(p_package_size)) THEN
  RAISE EXCEPTION 'تحقق من نوع العبوة والكمية بداخلها' USING ERRCODE='22023';
 END IF;
 base_unit:=CASE p_package_type WHEN 'كرتون' THEN 'حبة' ELSE 'كيلو' END;
 SELECT * INTO item FROM public.products WHERE id=p_product_id AND active FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'الصنف غير متاح' USING ERRCODE='22023'; END IF;
 IF item.unit NOT IN (p_package_type,base_unit) THEN
  RAISE EXCEPTION 'اختر عبوة تناسب وحدة الصنف الحالية: %',item.unit USING ERRCODE='22023';
 END IF;
 factor:=CASE WHEN item.unit=p_package_type THEN p_package_size ELSE 1 END;
 IF base_unit='حبة' AND EXISTS(SELECT 1 FROM public.stock WHERE product_id=item.id AND quantity*factor<>trunc(quantity*factor)) THEN
  RAISE EXCEPTION 'التحويل ينتج أجزاء من قطعة في الرصيد. صحح الرصيد أو حجم الكرتون أولًا' USING ERRCODE='22023';
 END IF;
 SELECT COALESCE(jsonb_agg(jsonb_build_object('warehouse',w.name,'before',s.quantity,'after',s.quantity*factor,
   'id',s.id,'updated_at',s.updated_at) ORDER BY s.id),'[]') INTO balances
 FROM public.stock s JOIN public.warehouses w ON w.id=s.warehouse_id WHERE s.product_id=item.id;
 state:=md5(jsonb_build_array(item.id,item.unit,item.unit_price,item.min_stock,item.package_type,item.package_size,p_package_type,p_package_size,balances)::text);
 IF p_token IS NULL THEN
  RETURN jsonb_build_object('token',state,'old_unit',item.unit,'new_unit',base_unit,'old_price',item.unit_price,
    'new_price',item.unit_price/factor,'balances',balances);
 END IF;
 IF item.package_type=p_package_type AND item.package_size=p_package_size AND item.unit=base_unit THEN
  RETURN jsonb_build_object('success',true);
 END IF;
 IF p_token IS DISTINCT FROM state THEN
  RAISE EXCEPTION 'تغيّر رصيد الصنف أو إعداداته. أعد المعاينة قبل الاعتماد' USING ERRCODE='40001';
 END IF;
 IF item.unit<>base_unit THEN
  IF EXISTS(SELECT 1 FROM public.stock_receipts WHERE product_id=item.id AND unit_snapshot<>item.unit)
     OR EXISTS(SELECT 1 FROM public.stock_issues WHERE product_id=item.id AND unit_snapshot<>item.unit) THEN
   RAISE EXCEPTION 'للصنف حركات بوحدات مختلفة. راجع السجل قبل التحويل' USING ERRCODE='22023';
  END IF;
  UPDATE public.stock_receipts SET unit_snapshot=COALESCE(unit_snapshot,item.unit),stock_quantity_factor=factor
   WHERE product_id=item.id;
  UPDATE public.stock_issues SET unit_snapshot=COALESCE(unit_snapshot,item.unit),stock_quantity_factor=factor
   WHERE product_id=item.id;
  UPDATE public.stock SET quantity=quantity*factor,updated_at=clock_timestamp() WHERE product_id=item.id;
 END IF;
 UPDATE public.products SET unit=base_unit,package_type=p_package_type,package_size=p_package_size,
  unit_price=CASE WHEN factor=1 THEN unit_price ELSE unit_price/factor END,min_stock=min_stock*factor WHERE id=item.id;
 RETURN jsonb_build_object('success',true);
END $$;

CREATE FUNCTION public.configure_product_package_v1(p_product_id uuid,p_package_type text,p_package_size numeric,p_token text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.configure_product_package_v1(p_product_id,p_package_type,p_package_size,p_token)
$$;
REVOKE ALL ON FUNCTION public.configure_product_package_v1(uuid,text,numeric,text),
 inventory_private.configure_product_package_v1(uuid,text,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.configure_product_package_v1(uuid,text,numeric,text),
 inventory_private.configure_product_package_v1(uuid,text,numeric,text) TO authenticated;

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
 PERFORM pg_advisory_xact_lock(hashtextextended(p_barcode,23));
 SELECT id INTO v_product FROM public.products WHERE barcode=p_barcode FOR UPDATE;
 IF FOUND THEN
   IF NOT EXISTS(SELECT 1 FROM public.products WHERE id=v_product AND active) THEN
    RAISE EXCEPTION 'هذا الصنف معطل. فعّله من إدارة الأصناف قبل الاستلام' USING ERRCODE='22023';
   END IF;
   IF NOT EXISTS(SELECT 1 FROM public.products WHERE id=v_product AND unit=p_unit) THEN
    RAISE EXCEPTION 'تغيرت وحدة الصنف. حدّث بيانات الباركود قبل الاستلام' USING ERRCODE='22023';
   END IF;
   UPDATE public.products SET unit_price=p_price WHERE id=v_product;
 ELSE
   IF EXISTS(SELECT 1 FROM public.products WHERE lower(regexp_replace(btrim(name),'\s+',' ','g'))=lower(regexp_replace(btrim(p_name),'\s+',' ','g'))) THEN
    RAISE EXCEPTION 'اسم الصنف موجود مسبقًا. استخدم الباركود القديم لإضافة الكمية إلى الصنف الموجود' USING ERRCODE='23505';
   END IF;
   INSERT INTO public.products(name,barcode,unit,category,min_stock,unit_price,active)
   VALUES(btrim(p_name),p_barcode,p_unit,p_category,p_min_stock,p_price,true)
   ON CONFLICT(barcode) DO UPDATE SET unit_price=EXCLUDED.unit_price
    WHERE products.active AND products.unit=EXCLUDED.unit
   RETURNING id INTO v_product;
   IF v_product IS NULL THEN RAISE EXCEPTION 'تغير الصنف. حدّث بيانات الباركود' USING ERRCODE='22023'; END IF;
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
$function$;

CREATE FUNCTION inventory_private.receive_by_package_v1(
 p_request_id uuid,p_warehouse_id uuid,p_name text,p_barcode text,p_unit text,p_category text,
 p_quantity numeric,p_price numeric,p_min_stock numeric,p_note text,p_package_type text,p_package_size numeric
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE actor uuid:=auth.uid(); item public.products%ROWTYPE; prior public.stock_receipts%ROWTYPE;
 request jsonb; reply jsonb; item_id uuid; base_qty numeric; base_price numeric;
BEGIN
 IF actor IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'غير مصرح بالاستلام' USING ERRCODE='42501';
 END IF;
 IF p_request_id IS NULL OR p_barcode IS NULL OR p_barcode !~ '^[0-9]{8,14}$'
  OR p_package_size IS NULL OR p_package_size<=0 OR p_package_size>1000000
  OR p_quantity IS NULL OR p_quantity<=0 OR p_quantity<>trunc(p_quantity) OR p_quantity>1000000
  OR p_price IS NULL OR p_price<0 OR p_price::text IN ('NaN','Infinity','-Infinity')
  OR NOT COALESCE(
   (p_package_type='كرتون' AND p_unit='حبة' AND p_package_size=trunc(p_package_size)) OR
   (p_package_type='كيس' AND p_unit='كيلو'),false) THEN
  RAISE EXCEPTION 'أدخل عدد العبوات الكامل وسعر العبوة وحجمها الصحيح' USING ERRCODE='22023';
 END IF;
 request:=jsonb_build_object('warehouse',p_warehouse_id,'name',p_name,'barcode',p_barcode,'base_unit',p_unit,
  'category',p_category,'quantity',p_quantity,'price',p_price,'min_stock',p_min_stock,'note',p_note,
  'type',p_package_type,'size',p_package_size);
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,0));
 SELECT * INTO prior FROM public.stock_receipts WHERE id=p_request_id;
 IF FOUND THEN
  IF prior.received_by IS DISTINCT FROM actor OR prior.package_receipt IS DISTINCT FROM request THEN
   RAISE EXCEPTION 'رقم العملية مستخدم لبيانات مختلفة' USING ERRCODE='22023';
  END IF;
  RETURN jsonb_build_object('success',true,'replayed',true,'receipt_id',prior.id,'product_id',prior.product_id,
    'unit',p_unit,'base_quantity',p_quantity*p_package_size,'created_at',prior.created_at);
 END IF;

 PERFORM pg_advisory_xact_lock(hashtextextended(p_barcode,23));
 SELECT * INTO item FROM public.products WHERE barcode=p_barcode FOR UPDATE;
 IF FOUND AND (NOT item.active OR item.unit IS DISTINCT FROM p_unit OR item.package_type IS DISTINCT FROM p_package_type
   OR item.package_size IS DISTINCT FROM p_package_size) THEN
  RAISE EXCEPTION 'إعداد العبوة الحالي لا يطابق الطلب. حدّث بيانات الصنف قبل الحفظ' USING ERRCODE='22023';
 END IF;
 base_qty:=p_quantity*p_package_size; base_price:=p_price/p_package_size;
 reply:=inventory_private.receive_inventory_v1(p_request_id,p_warehouse_id,p_name,p_barcode,p_unit,p_category,
  base_qty,base_price,p_min_stock,p_note);
 item_id:=(reply->>'product_id')::uuid;
 IF item.id IS NULL THEN
  UPDATE public.products SET package_type=p_package_type,package_size=p_package_size
   WHERE id=item_id AND package_type IS NULL AND unit=p_unit;
  IF NOT FOUND THEN
   RAISE EXCEPTION 'تغيّرت إعدادات الصنف أثناء الحفظ. حدّث الباركود وأعد المحاولة' USING ERRCODE='40001';
  END IF;
 END IF;
 UPDATE public.stock_receipts SET package_receipt=request WHERE id=p_request_id;
 RETURN reply||jsonb_build_object('base_quantity',base_qty,'base_price',base_price);
END $$;
CREATE FUNCTION public.receive_by_package_v1(p_request_id uuid,p_warehouse_id uuid,p_name text,p_barcode text,p_unit text,
 p_category text,p_quantity numeric,p_price numeric,p_min_stock numeric,p_note text,p_package_type text,p_package_size numeric)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.receive_by_package_v1(p_request_id,p_warehouse_id,p_name,p_barcode,p_unit,p_category,p_quantity,p_price,
 p_min_stock,p_note,p_package_type,p_package_size)
$$;
REVOKE ALL ON FUNCTION public.receive_by_package_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text,text,numeric),
 inventory_private.receive_by_package_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text,text,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.receive_by_package_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text,text,numeric),
 inventory_private.receive_by_package_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text,text,numeric) TO authenticated;

CREATE FUNCTION inventory_private.verify_issue_unit_v1(p_request_id uuid,p_product_id uuid,p_expected text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE base_unit text; package_name text;
BEGIN
 IF auth.uid() IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'غير مصرح بالصرف' USING ERRCODE='42501';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,3));
 IF EXISTS(SELECT 1 FROM public.stock_issues WHERE id=p_request_id) THEN RETURN; END IF;
 SELECT unit,package_type INTO base_unit,package_name FROM public.products WHERE id=p_product_id FOR SHARE;
 IF (p_expected IS NULL AND package_name IS NOT NULL)
  OR (p_expected IS NOT NULL AND p_expected IS DISTINCT FROM base_unit) THEN
  RAISE EXCEPTION 'تغيرت وحدة الصرف. حدّث الصفحة وأعد اختيار الصنف' USING ERRCODE='22023';
 END IF;
END $$;
REVOKE ALL ON FUNCTION inventory_private.verify_issue_unit_v1(uuid,uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION inventory_private.verify_issue_unit_v1(uuid,uuid,text) TO authenticated;

CREATE FUNCTION public.issue_to_recipient_v2(p_request_id uuid,p_warehouse_id uuid,p_product_id uuid,p_quantity numeric,
 p_department_id uuid,p_recipient_id uuid,p_reason text,p_note text,p_unit text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 PERFORM inventory_private.verify_issue_unit_v1(p_request_id,p_product_id,p_unit);
 IF p_unit IN ('حبة','كرتون','كيس','علبة','صندوق') AND p_quantity<>trunc(p_quantity) THEN
  RAISE EXCEPTION 'أدخل عددًا صحيحًا لهذه الوحدة' USING ERRCODE='22023';
 END IF;
 RETURN inventory_private.issue_to_recipient(p_request_id,p_warehouse_id,p_product_id,p_quantity,p_department_id,p_recipient_id,p_reason,p_note);
END $$;
REVOKE ALL ON FUNCTION public.issue_to_recipient_v2(uuid,uuid,uuid,numeric,uuid,uuid,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.issue_to_recipient_v2(uuid,uuid,uuid,numeric,uuid,uuid,text,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.issue_to_recipient(p_request_id uuid, p_warehouse_id uuid, p_product_id uuid, p_quantity numeric, p_department_id uuid, p_recipient_id uuid, p_reason text, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM inventory_private.verify_issue_unit_v1(p_request_id,p_product_id,NULL);
 RETURN inventory_private.issue_to_recipient(p_request_id,p_warehouse_id,p_product_id,p_quantity,p_department_id,p_recipient_id,p_reason,p_note);
END;
$function$;

CREATE OR REPLACE FUNCTION public.issue_stock_to_department_v1(p_request_id uuid, p_warehouse_id uuid, p_product_id uuid, p_quantity numeric, p_received_by_name text, p_department_id uuid, p_reason text, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM inventory_private.verify_issue_unit_v1(p_request_id,p_product_id,NULL);
 RETURN inventory_private.issue_stock_to_department_v1(p_request_id,p_warehouse_id,p_product_id,p_quantity,p_received_by_name,p_department_id,p_reason,p_note);
END;
$function$;

CREATE OR REPLACE FUNCTION inventory_private.correct_movement_v1(p_action text, p_table text, p_id uuid, p_quantity numeric DEFAULT NULL::numeric, p_token text DEFAULT NULL::text, p_request_id uuid DEFAULT NULL::uuid, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '5s'
AS $function$
DECLARE row_data jsonb; original jsonb; prior inventory_private.movement_corrections_v1%ROWTYPE; stock_id uuid; stock_qty numeric; delta numeric; old_qty numeric; history jsonb; actor text;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role()='admin',false)=false THEN RAISE EXCEPTION 'تصحيح العمليات متاح للمدير فقط' USING ERRCODE='42501';END IF;
 IF p_table IS NULL OR p_table NOT IN ('stock_issues','stock_receipts') OR p_id IS NULL THEN RAISE EXCEPTION 'عملية غير صالحة' USING ERRCODE='22023';END IF;
 EXECUTE format('SELECT to_jsonb(x) FROM public.%I x WHERE id=$1',p_table) INTO original USING p_id;
 IF original IS NULL THEN RAISE EXCEPTION 'العملية غير موجودة' USING ERRCODE='22023';END IF;
 IF p_action='get' THEN
 SELECT COALESCE(jsonb_agg(to_jsonb(x) ORDER BY created_at DESC),'[]') INTO history FROM (SELECT old_quantity,new_quantity,reason,actor_name,created_at FROM inventory_private.movement_corrections_v1 WHERE table_name=p_table AND movement_id=p_id ORDER BY created_at DESC LIMIT 10)x;
 RETURN jsonb_build_object('record',original,'stock_factor',COALESCE((original->>'stock_quantity_factor')::numeric,1),'token',md5(original::text),'product',(SELECT to_jsonb(p) FROM public.products p WHERE id=(original->>'product_id')::uuid),'stock',(SELECT quantity FROM public.stock WHERE product_id=(original->>'product_id')::uuid AND warehouse_id=(original->>'warehouse_id')::uuid),'history',history);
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
 delta:=(p_quantity-old_qty)*COALESCE((row_data->>'stock_quantity_factor')::numeric,1)*CASE WHEN p_table='stock_receipts' THEN 1 ELSE -1 END;
 IF stock_qty+delta<0 THEN RAISE EXCEPTION 'التصحيح سيجعل المخزون سالبًا. الرصيد الحالي % والفارق %',stock_qty,delta USING ERRCODE='22023';END IF;
 UPDATE public.stock SET quantity=quantity+delta,updated_at=clock_timestamp() WHERE id=stock_id;
 EXECUTE format('UPDATE public.%I SET quantity=$1 WHERE id=$2',p_table) USING p_quantity,p_id;
 SELECT COALESCE(NULLIF(full_name,''),'مدير') INTO actor FROM public.user_roles WHERE user_id=auth.uid();
 INSERT INTO inventory_private.movement_corrections_v1(id,table_name,movement_id,old_quantity,new_quantity,reason,actor_id,actor_name,before_record) VALUES(p_request_id,p_table,p_id,old_qty,p_quantity,btrim(p_reason),auth.uid(),actor,row_data);
 RETURN jsonb_build_object('success',true,'replayed',false,'remaining',stock_qty+delta);
END $function$;

CREATE OR REPLACE FUNCTION inventory_private.save_issue_batch_v1(p_request_id uuid, p_warehouse_id uuid, p_department_id uuid, p_recipient_id uuid, p_items jsonb, p_reason text, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '5s'
AS $function$
DECLARE
 actor uuid:=auth.uid(); payload jsonb; prior inventory_private.issue_batches_v1%ROWTYPE;
 line record; issued jsonb; lines jsonb:='[]'; answer jsonb;
 available numeric; item_name text; item_unit text; package_name text; price numeric;
 batch_note text; department text; recipient text;
BEGIN
 IF actor IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'ليس لديك صلاحية الصرف' USING ERRCODE='42501';
 END IF;
 IF p_request_id IS NULL OR p_warehouse_id IS NULL OR p_department_id IS NULL OR p_recipient_id IS NULL
    OR jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR length(COALESCE(p_note,''))>1000 THEN
  RAISE EXCEPTION 'تحقق من المخزن والقسم والمستلم والأصناف والملاحظات' USING ERRCODE='22023';
 END IF;
 IF jsonb_array_length(p_items) NOT BETWEEN 1 AND 50 THEN
  RAISE EXCEPTION 'أضف من صنف واحد إلى ٥٠ صنفًا للسند' USING ERRCODE='22023';
 END IF;
 payload:=jsonb_build_object('warehouse',p_warehouse_id,'department',p_department_id,'recipient',p_recipient_id,
                             'items',p_items,'reason',p_reason,'note',p_note);
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,17));
 SELECT * INTO prior FROM inventory_private.issue_batches_v1 WHERE id=p_request_id;
 IF FOUND THEN
  IF prior.actor_id IS DISTINCT FROM actor OR prior.payload IS DISTINCT FROM payload THEN
   RAISE EXCEPTION 'رقم السند مستخدم لطلب آخر' USING ERRCODE='22023';
  END IF;
  RETURN prior.result||jsonb_build_object('replayed',true);
 END IF;

 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_items) AS item(value)
           WHERE jsonb_typeof(value) IS DISTINCT FROM 'object'
              OR jsonb_typeof(value->'product_id') IS DISTINCT FROM 'string'
              OR (value->>'product_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
              OR jsonb_typeof(value->'quantity') IS DISTINCT FROM 'number') THEN
  RAISE EXCEPTION 'راجع الأصناف والكميات في السند' USING ERRCODE='22023';
 END IF;
 IF (SELECT count(DISTINCT i.product_id) FROM jsonb_to_recordset(p_items) i(product_id uuid))
     <>jsonb_array_length(p_items) THEN
  RAISE EXCEPTION 'أدرج كل صنف مرة واحدة في السند' USING ERRCODE='22023';
 END IF;

 SELECT d.name INTO department FROM inventory_private.departments_v1 d WHERE d.id=p_department_id AND d.active FOR SHARE;
 SELECT r.name INTO recipient FROM inventory_private.department_recipients r
 WHERE r.id=p_recipient_id AND r.department_id=p_department_id AND r.active FOR SHARE;
 IF department IS NULL OR recipient IS NULL THEN
  RAISE EXCEPTION 'اختر مستلمًا فعالًا من القسم نفسه' USING ERRCODE='22023';
 END IF;

 -- Take product locks before stock locks and use the same product order in every batch.
 PERFORM p.id FROM public.products p JOIN jsonb_to_recordset(p_items) i(product_id uuid) ON i.product_id=p.id
 ORDER BY p.id FOR SHARE OF p;
 batch_note:='سند صرف #'||p_request_id::text||CASE WHEN nullif(btrim(p_note),'') IS NULL THEN '' ELSE E'\n'||btrim(p_note) END;
 FOR line IN
  SELECT (value->>'product_id')::uuid AS product_id,(value->>'quantity')::numeric AS quantity,value->>'unit' AS expected_unit,ord
  FROM jsonb_array_elements(p_items) WITH ORDINALITY AS i(value,ord) ORDER BY 1
 LOOP
  SELECT p.name,p.unit,p.package_type INTO item_name,item_unit,package_name FROM public.products p WHERE p.id=line.product_id AND p.active;
  IF NOT FOUND THEN RAISE EXCEPTION 'أحد أصناف السند غير فعّال. راجع قائمة الأصناف.' USING ERRCODE='22023'; END IF;
  IF (line.expected_unit IS NULL AND package_name IS NOT NULL) OR (line.expected_unit IS NOT NULL AND line.expected_unit<>item_unit) THEN
   RAISE EXCEPTION 'تغيرت وحدة «%». حدّث الصفحة وأعد اختيار الصنف',item_name USING ERRCODE='22023';
  END IF;
  IF line.quantity<=0 OR (btrim(item_unit) IN ('حبة','كرتون','كيس','علبة','صندوق') AND line.quantity<>trunc(line.quantity)) THEN
   RAISE EXCEPTION 'الكمية غير صالحة للصنف «%»',item_name USING ERRCODE='22023';
  END IF;
  SELECT s.quantity INTO available FROM public.stock s
  WHERE s.warehouse_id=p_warehouse_id AND s.product_id=line.product_id FOR UPDATE;
  IF NOT FOUND OR available<line.quantity THEN
   RAISE EXCEPTION 'رصيد «%» غير كافٍ. المتاح % %.',item_name,COALESCE(available,0),item_unit USING ERRCODE='22023';
  END IF;
 END LOOP;

 FOR line IN
  SELECT (value->>'product_id')::uuid AS product_id,(value->>'quantity')::numeric AS quantity,ord
  FROM jsonb_array_elements(p_items) WITH ORDINALITY AS i(value,ord) ORDER BY ord
 LOOP
  SELECT p.name,p.unit INTO item_name,item_unit FROM public.products p WHERE p.id=line.product_id;
  DECLARE issue_id uuid:=gen_random_uuid();
  BEGIN
   issued:=inventory_private.issue_to_recipient(issue_id,p_warehouse_id,line.product_id,line.quantity,p_department_id,p_recipient_id,p_reason,batch_note);
   SELECT COALESCE(i.unit_price_exact,i.unit_price_snapshot) INTO price FROM public.stock_issues i WHERE i.id=issue_id;
   lines:=lines||jsonb_build_array(jsonb_build_object('id',issue_id,'product_name',item_name,
     'unit',item_unit,'quantity',line.quantity,'unit_price',price,'remaining',issued->'remaining'));
  END;
 END LOOP;
 answer:=jsonb_build_object('success',true,'batch_id',p_request_id,'department',department,'recipient_name',recipient,
                            'created_at',clock_timestamp(),'reason',p_reason,'note',p_note,'lines',lines);
 INSERT INTO inventory_private.issue_batches_v1(id,actor_id,payload,result) VALUES(p_request_id,actor,payload,answer);
 RETURN answer||jsonb_build_object('replayed',false);
END $function$;

CREATE OR REPLACE FUNCTION inventory_private.read_issue_batch_v1(p_batch_id uuid, p_issue_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE summary jsonb; lines jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse','viewer'),false) THEN
  RAISE EXCEPTION 'ليس لديك صلاحية قراءة سجل الصرف' USING ERRCODE='42501';
 END IF;
 SELECT b.result INTO summary FROM inventory_private.issue_batches_v1 b WHERE b.id=p_batch_id
 AND EXISTS(SELECT 1 FROM jsonb_array_elements(b.result->'lines') AS line(item) WHERE item->>'id'=p_issue_id::text);
 IF NOT FOUND THEN RAISE EXCEPTION 'سند الصرف غير موجود' USING ERRCODE='22023'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.stock_issues WHERE id=p_issue_id) THEN
  RAISE EXCEPTION 'حركة الصرف غير موجودة في السجل' USING ERRCODE='22023';
 END IF;
 SELECT jsonb_agg(line.item||jsonb_build_object('quantity',i.quantity,'unit_price',COALESCE(i.unit_price_exact,i.unit_price_snapshot)) ORDER BY line.ord)
 INTO lines FROM jsonb_array_elements(summary->'lines') WITH ORDINALITY AS line(item,ord)
 JOIN public.stock_issues i ON i.id=(line.item->>'id')::uuid;
 RETURN summary||jsonb_build_object('lines',COALESCE(lines,'[]'));
END $function$;

CREATE OR REPLACE FUNCTION public.search_inventory_operations(p_from timestamp with time zone, p_until timestamp with time zone, p_query text DEFAULT ''::text, p_kind text DEFAULT ''::text, p_before_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_before_id uuid DEFAULT NULL::uuid, p_before_table text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
 actor_role text := public.current_user_role();
 result jsonb;
BEGIN
 IF NOT COALESCE(actor_role IN ('admin','warehouse','viewer'),false) THEN
   RAISE EXCEPTION 'الحساب لا يملك صلاحية قراءة العمليات' USING ERRCODE='42501';
 END IF;
 IF p_from IS NULL OR p_until IS NULL OR p_from>=p_until OR length(COALESCE(p_query,''))>160
    OR p_kind IS NULL OR p_kind NOT IN ('','issue','receipt','adjustment')
    OR (p_before_at IS NOT NULL AND (p_before_id IS NULL OR p_before_table IS NULL OR p_before_table NOT IN ('stock_issues','stock_receipts'))) THEN
   RAISE EXCEPTION 'تحقق من تواريخ البحث ونوع العملية' USING ERRCODE='22023';
 END IF;

 WITH terms AS (
   SELECT term FROM regexp_split_to_table(
     lower(translate(btrim(COALESCE(p_query,'')),'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789')),
     '[[:space:]]+'
   ) AS t(term) WHERE term<>''
 ), ledger AS (
   SELECT i.id,i.created_at,i.product_id,i.quantity,COALESCE(i.unit_price_exact,i.unit_price_snapshot) AS unit_price_snapshot,i.note,i.unit_snapshot,NULL::jsonb AS package_receipt,
          i.received_by_name,i.department_name,i.reason,'stock_issues' AS table_name,'issue' AS movement_type
   FROM public.stock_issues i WHERE i.created_at>=p_from AND i.created_at<p_until AND p_kind<>'receipt'
   UNION ALL
   SELECT r.id,r.created_at,r.product_id,r.quantity,r.unit_price_snapshot,r.note,r.unit_snapshot,r.package_receipt,
          NULL::text,NULL::text,NULL::text,'stock_receipts','receipt'
   FROM public.stock_receipts r WHERE r.created_at>=p_from AND r.created_at<p_until AND p_kind<>'issue'
 ), matching AS NOT MATERIALIZED (
   SELECT l.id,l.created_at,l.quantity,l.unit_price_snapshot,l.note,l.received_by_name,l.department_name,l.reason,
          l.package_receipt,l.table_name AS "table",l.movement_type,k.kind,
          jsonb_build_object('name',p.name,'barcode',p.barcode,'unit',COALESCE(l.unit_snapshot,p.unit)) AS product
   FROM ledger l
   LEFT JOIN public.products p ON p.id=l.product_id
   CROSS JOIN LATERAL (
     SELECT CASE WHEN COALESCE(l.department_name,'')='' AND (
        btrim(COALESCE(l.reason,'')) IN ('جرد فعلي','تسوية جرد','تسوية جرد فعلي')
        OR btrim(COALESCE(l.note,'')) ~ '^(تسوية (جلسة )?جرد|جلسة جرد|الجرد الفعلي|جرد فعلي)($|[ :])'
       ) THEN 'adjustment' ELSE l.movement_type END AS kind
   ) k
   WHERE (p_kind='' OR k.kind=p_kind)
   AND NOT EXISTS (
     SELECT 1 FROM terms t WHERE strpos(
       lower(translate(concat_ws(' ',p.name,p.barcode,l.received_by_name,l.department_name),
                       '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789')),t.term
     )=0
   )
 ), page AS MATERIALIZED (
   SELECT * FROM matching m WHERE p_before_at IS NULL
       OR (m.created_at,m.id,m."table") < (p_before_at,p_before_id,p_before_table)
   ORDER BY m.created_at DESC,m.id DESC,m."table" DESC LIMIT 51
 )
 SELECT jsonb_build_object(
   'role',actor_role,
   'rows',(SELECT COALESCE(jsonb_agg(to_jsonb(w) ORDER BY w.created_at DESC,w.id DESC,w."table" DESC),'[]'::jsonb)
           FROM (SELECT * FROM page ORDER BY created_at DESC,id DESC,"table" DESC LIMIT 50) w),
   'has_more',(SELECT count(*)>50 FROM page),
   'counts',CASE WHEN p_before_at IS NULL THEN (
      SELECT jsonb_build_object('total',count(*),'issue',count(*) FILTER(WHERE kind='issue'),
         'receipt',count(*) FILTER(WHERE kind='receipt'),'adjustment',count(*) FILTER(WHERE kind='adjustment')) FROM matching
   ) ELSE NULL END
 ) INTO result;
 RETURN result;
END $function$;

CREATE OR REPLACE VIEW public.stock_movements WITH (security_invoker=true) AS
SELECT r.id,
    r.warehouse_id,
    r.product_id,
    'receipt'::text AS movement_type,
    r.quantity,
    NULL::numeric AS unit_price,
    r.received_by,
    NULL::text AS received_by_name,
    NULL::text AS reason,
    NULL::text AS issued_by,
    r.note,
    r.created_at,
    NULL::text AS department_name,r.unit_snapshot,r.unit_price_snapshot AS unit_price_exact
   FROM stock_receipts r
UNION ALL
 SELECT i.id,
    i.warehouse_id,
    i.product_id,
    'issue'::text AS movement_type,
    i.quantity,
    i.unit_price_snapshot AS unit_price,
    NULL::uuid AS received_by,
    i.received_by_name,
    i.reason,
    i.issued_by::text AS issued_by,
    i.note,
    i.created_at,
    i.department_name,i.unit_snapshot,i.unit_price_exact
   FROM stock_issues i;

CREATE OR REPLACE FUNCTION inventory_private.export_inventory_v3()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE d jsonb; counts jsonb;
BEGIN
 PERFORM inventory_private.require_backup_admin();
 -- A single SELECT uses one MVCC snapshot for all five authoritative tables.
 SELECT jsonb_build_object(
 'products',COALESCE((SELECT jsonb_agg((to_jsonb(p)-ARRAY['package_type','package_size']||CASE WHEN p.package_type IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('package_type',p.package_type) END||CASE WHEN p.package_size IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('package_size',p.package_size) END) ORDER BY id) FROM public.products p),'[]'::jsonb),
 'warehouses',COALESCE((SELECT jsonb_agg(to_jsonb(w) ORDER BY id) FROM public.warehouses w),'[]'::jsonb),
 'stock',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY id) FROM public.stock s),'[]'::jsonb),
 'stock_receipts',COALESCE((SELECT jsonb_agg((to_jsonb(r)-ARRAY['unit_snapshot','stock_quantity_factor','package_receipt']||CASE WHEN r.unit_snapshot IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('unit_snapshot',r.unit_snapshot) END||CASE WHEN r.stock_quantity_factor IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('stock_quantity_factor',r.stock_quantity_factor) END||CASE WHEN r.package_receipt IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('package_receipt',r.package_receipt) END) ORDER BY id) FROM public.stock_receipts r),'[]'::jsonb),
 'stock_issues',COALESCE((SELECT jsonb_agg(((to_jsonb(i)-'department_name'-'request_payload'-'recipient_id'-ARRAY['unit_snapshot','stock_quantity_factor','unit_price_exact']||CASE WHEN i.unit_snapshot IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('unit_snapshot',i.unit_snapshot) END||CASE WHEN i.stock_quantity_factor IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('stock_quantity_factor',i.stock_quantity_factor) END||CASE WHEN i.unit_price_exact IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('unit_price_exact',i.unit_price_exact) END)||CASE WHEN i.department_name IS NOT NULL THEN jsonb_build_object('department_name',i.department_name) ELSE '{}'::jsonb END||CASE WHEN i.request_payload IS NOT NULL THEN jsonb_build_object('request_payload',i.request_payload) ELSE '{}'::jsonb END||CASE WHEN i.recipient_id IS NOT NULL THEN jsonb_build_object('recipient_id',i.recipient_id) ELSE '{}'::jsonb END) ORDER BY id) FROM public.stock_issues i),'[]'::jsonb)) INTO d;
 SELECT jsonb_object_agg(key,jsonb_array_length(value)) INTO counts FROM jsonb_each(d);
 RETURN jsonb_build_object('backup_version',3,'source','Sumer Rest Inventory',
 'project_ref','zplrwgngaoyqyuvklnlq','scope','inventory_data','created_at',statement_timestamp(),
 'counts',counts,'checksum',encode(sha256(convert_to(d::text,'UTF8')),'hex'),'data',d);
END $function$;
CREATE FUNCTION inventory_private.guard_packaged_piece_balance_v1()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $
BEGIN
 IF NEW.quantity<>trunc(NEW.quantity) AND EXISTS(
  SELECT 1 FROM public.products WHERE id=NEW.product_id AND package_type='كرتون' AND unit='حبة'
 ) THEN
  RAISE EXCEPTION 'رصيد هذا الصنف يجب أن يكون عددًا صحيحًا من القطع' USING ERRCODE='23514';
 END IF;
 RETURN NEW;
END $;
CREATE TRIGGER guard_packaged_piece_balance_v1 BEFORE INSERT OR UPDATE OF quantity,product_id ON public.stock
FOR EACH ROW EXECUTE FUNCTION inventory_private.guard_packaged_piece_balance_v1();
REVOKE ALL ON FUNCTION inventory_private.guard_packaged_piece_balance_v1() FROM PUBLIC,anon,authenticated;

NOTIFY pgrst,'reload schema';
