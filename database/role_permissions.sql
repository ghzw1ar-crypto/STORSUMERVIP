-- Enforce active application roles in the database.
CREATE SCHEMA IF NOT EXISTS inventory_private;
REVOKE ALL ON SCHEMA inventory_private FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA inventory_private TO authenticated;
CREATE OR REPLACE FUNCTION inventory_private.active_role() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT role FROM public.user_roles WHERE auth.uid() IS NOT NULL AND user_id=auth.uid() AND active=true LIMIT 1
$$;
REVOKE ALL ON FUNCTION inventory_private.active_role() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION inventory_private.active_role() TO authenticated;
CREATE OR REPLACE FUNCTION inventory_private.issue_stock(p_warehouse_id uuid, p_product_id uuid, p_quantity numeric, p_received_by_name text, p_reason text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_current numeric;
    v_name text;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role() IN ('admin','warehouse'), false)=false THEN RAISE EXCEPTION 'ليس لديك صلاحية تنفيذ هذه العملية' USING ERRCODE='42501'; END IF;


    IF p_quantity IS NULL OR p_quantity <= 0 OR p_quantity::text IN ('NaN','Infinity','-Infinity') THEN
        RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر';
    END IF;

    SELECT quantity
    INTO v_current
    FROM public.stock
    WHERE warehouse_id = p_warehouse_id
      AND product_id = p_product_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'الصنف غير موجود في المخزن';
    END IF;

    IF v_current < p_quantity THEN
        RAISE EXCEPTION
        'الكمية غير كافية. الموجود % والمطلوب %',
        v_current, p_quantity;
    END IF;

    SELECT name
    INTO v_name
    FROM public.products
    WHERE id = p_product_id;

    UPDATE public.stock
    SET
        quantity = quantity - p_quantity,
        updated_at = now()
    WHERE warehouse_id = p_warehouse_id
      AND product_id = p_product_id;

    INSERT INTO public.stock_issues
    (
        warehouse_id,
        product_id,
        quantity,
        received_by_name,
        reason,
        issued_by
    )
    VALUES
    (
        p_warehouse_id,
        p_product_id,
        p_quantity,
        p_received_by_name,
        p_reason,
        auth.uid()
    );

    RETURN json_build_object(
        'success', true,
        'product_name', v_name,
        'issued', p_quantity,
        'remaining', v_current - p_quantity
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.issue_stock(p_warehouse_id uuid, p_product_id uuid, p_quantity numeric, p_received_by_name text, p_reason text) RETURNS json LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.issue_stock(p_warehouse_id,p_product_id,p_quantity,p_received_by_name,p_reason) $$;
REVOKE ALL ON FUNCTION public.issue_stock(uuid,uuid,numeric,text,text),inventory_private.issue_stock(uuid,uuid,numeric,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.issue_stock(uuid,uuid,numeric,text,text),inventory_private.issue_stock(uuid,uuid,numeric,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION inventory_private.receive_stock(p_warehouse_id uuid, p_product_id uuid, p_quantity numeric, p_note text DEFAULT NULL::text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_current numeric;
  v_product_name text;
  v_new_quantity numeric;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role() IN ('admin','warehouse'), false)=false THEN RAISE EXCEPTION 'ليس لديك صلاحية تنفيذ هذه العملية' USING ERRCODE='42501'; END IF;


  IF p_quantity IS NULL OR p_quantity <= 0 OR p_quantity::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر';
  END IF;

  SELECT name
  INTO v_product_name
  FROM public.products
  WHERE id = p_product_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'الصنف غير موجود';
  END IF;

  SELECT quantity
  INTO v_current
  FROM public.stock
  WHERE warehouse_id = p_warehouse_id
    AND product_id = p_product_id
  FOR UPDATE;

  IF NOT FOUND THEN

    INSERT INTO public.stock (
      warehouse_id,
      product_id,
      quantity,
      updated_at
    )
    VALUES (
      p_warehouse_id,
      p_product_id,
      p_quantity,
      now()
    );

    v_new_quantity := p_quantity;

  ELSE

    v_new_quantity := v_current + p_quantity;

    UPDATE public.stock
    SET
      quantity = v_new_quantity,
      updated_at = now()
    WHERE warehouse_id = p_warehouse_id
      AND product_id = p_product_id;

  END IF;

  INSERT INTO public.stock_receipts (
    warehouse_id,
    product_id,
    quantity,
    note
  )
  VALUES (
    p_warehouse_id,
    p_product_id,
    p_quantity,
    p_note
  );

  RETURN json_build_object(
    'success', true,
    'product_name', v_product_name,
    'received', p_quantity,
    'remaining', v_new_quantity
  );

END;
$function$;

CREATE OR REPLACE FUNCTION public.receive_stock(p_warehouse_id uuid, p_product_id uuid, p_quantity numeric, p_note text DEFAULT NULL::text) RETURNS json LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.receive_stock(p_warehouse_id,p_product_id,p_quantity,p_note) $$;
REVOKE ALL ON FUNCTION public.receive_stock(uuid,uuid,numeric,text),inventory_private.receive_stock(uuid,uuid,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.receive_stock(uuid,uuid,numeric,text),inventory_private.receive_stock(uuid,uuid,numeric,text) TO authenticated;
CREATE OR REPLACE FUNCTION inventory_private.apply_inventory_adjustment(p_warehouse_id uuid, p_product_id uuid, p_actual numeric, p_note text DEFAULT 'جرد فعلي'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_stock public.stock%rowtype;
  v_diff numeric;
  v_id uuid;
begin
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role() IN ('admin'), false)=false THEN RAISE EXCEPTION 'ليس لديك صلاحية تنفيذ هذه العملية' USING ERRCODE='42501'; END IF;

  if p_actual is null or p_actual < 0 or p_actual::text in ('NaN','Infinity','-Infinity') then
    raise exception 'الكمية الفعلية غير صالحة';
  end if;

  select * into v_stock
  from public.stock
  where warehouse_id = p_warehouse_id and product_id = p_product_id
  for update;

  if not found then
    raise exception 'سجل المخزون غير موجود';
  end if;

  v_diff := p_actual - coalesce(v_stock.quantity,0);

  if v_diff = 0 then
    return jsonb_build_object('changed',false,'old_quantity',v_stock.quantity,'new_quantity',p_actual,'difference',0);
  end if;

  if v_diff < 0 then
    insert into public.stock_issues(warehouse_id,product_id,quantity,received_by_name,reason,issued_by,note,unit_price_snapshot)
    values(p_warehouse_id,p_product_id,abs(v_diff),'','جرد فعلي',auth.uid(),coalesce(p_note,'جرد فعلي'),coalesce((select unit_price from public.products where id=p_product_id),0))
    returning id into v_id;
  else
    insert into public.stock_receipts(warehouse_id,product_id,quantity,received_by,note,unit_price_snapshot)
    values(p_warehouse_id,p_product_id,v_diff,auth.uid(),coalesce(p_note,'جرد فعلي'),coalesce((select unit_price from public.products where id=p_product_id),0))
    returning id into v_id;
  end if;

  update public.stock
  set quantity = p_actual, updated_at = now()
  where id = v_stock.id;

  return jsonb_build_object('changed',true,'old_quantity',v_stock.quantity,'new_quantity',p_actual,'difference',v_diff,'movement_id',v_id);
end;
$function$;

CREATE OR REPLACE FUNCTION public.apply_inventory_adjustment(p_warehouse_id uuid, p_product_id uuid, p_actual numeric, p_note text DEFAULT 'جرد فعلي'::text) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.apply_inventory_adjustment(p_warehouse_id,p_product_id,p_actual,p_note) $$;
REVOKE ALL ON FUNCTION public.apply_inventory_adjustment(uuid,uuid,numeric,text),inventory_private.apply_inventory_adjustment(uuid,uuid,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.apply_inventory_adjustment(uuid,uuid,numeric,text),inventory_private.apply_inventory_adjustment(uuid,uuid,numeric,text) TO authenticated;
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
 INSERT INTO public.products(name,barcode,unit,category,min_stock,unit_price,active)
 VALUES(p_name,p_barcode,p_unit,p_category,p_min_stock,p_price,true)
 ON CONFLICT(barcode) DO UPDATE SET name=EXCLUDED.name,unit=EXCLUDED.unit,
   category=EXCLUDED.category,min_stock=EXCLUDED.min_stock,unit_price=EXCLUDED.unit_price,active=true
 RETURNING id INTO v_product;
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
   'product_id',v_product,'remaining',v_remaining,'created_at',v_created);
END;
$function$;

CREATE OR REPLACE FUNCTION public.receive_inventory_v1(p_request_id uuid, p_warehouse_id uuid, p_name text, p_barcode text, p_unit text, p_category text, p_quantity numeric, p_price numeric, p_min_stock numeric, p_note text) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.receive_inventory_v1(p_request_id,p_warehouse_id,p_name,p_barcode,p_unit,p_category,p_quantity,p_price,p_min_stock,p_note) $$;
REVOKE ALL ON FUNCTION public.receive_inventory_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text),inventory_private.receive_inventory_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.receive_inventory_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text),inventory_private.receive_inventory_v1(uuid,uuid,text,text,text,text,numeric,numeric,numeric,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.current_user_role() RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.active_role() $$;
CREATE OR REPLACE FUNCTION public.is_admin() RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT COALESCE(inventory_private.active_role()='admin',false) $$;
REVOKE ALL ON FUNCTION public.set_receipt_unit_price() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.set_receipt_unit_price() SET search_path='';
REVOKE ALL ON FUNCTION public.set_issue_unit_price() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.set_issue_unit_price() SET search_path='';
REVOKE ALL ON FUNCTION public.generate_product_barcode() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.generate_product_barcode() SET search_path='';
REVOKE ALL ON FUNCTION public.notify_stock_receipt() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.notify_stock_receipt() SET search_path='';
REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.is_admin() TO authenticated;
REVOKE ALL ON FUNCTION public.current_user_role() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.current_user_role() TO authenticated;
REVOKE ALL ON FUNCTION public.send_telegram_stock() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.send_telegram_stock() SET search_path='';
REVOKE ALL ON FUNCTION public.notify_stock_issue() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.notify_stock_issue() SET search_path='';
REVOKE ALL ON FUNCTION public.telegram_stock_receipt() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.telegram_stock_receipt() SET search_path='';
REVOKE ALL ON FUNCTION public.telegram_stock_issue() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.telegram_stock_issue() SET search_path='';
REVOKE ALL ON FUNCTION public.send_stock_to_telegram() FROM PUBLIC,anon,authenticated;
ALTER FUNCTION public.send_stock_to_telegram() SET search_path='';
DROP POLICY "authenticated_insert_stock_receipts" ON public.stock_receipts;
DROP POLICY "authenticated_select_stock_receipts" ON public.stock_receipts;
DROP POLICY "authenticated_update_stock_receipts" ON public.stock_receipts;
DROP POLICY "receipts_insert_anon" ON public.stock_receipts;
DROP POLICY "receipts_insert_authenticated" ON public.stock_receipts;
DROP POLICY "receipts_select_anon" ON public.stock_receipts;
DROP POLICY "receipts_select_authenticated" ON public.stock_receipts;
DROP POLICY "authenticated_insert_products" ON public.products;
DROP POLICY "authenticated_select_products" ON public.products;
DROP POLICY "authenticated_update_products" ON public.products;
DROP POLICY "products_delete_anon" ON public.products;
DROP POLICY "products_delete_authenticated" ON public.products;
DROP POLICY "products_insert_anon" ON public.products;
DROP POLICY "products_insert_authenticated" ON public.products;
DROP POLICY "products_select_anon" ON public.products;
DROP POLICY "products_select_authenticated" ON public.products;
DROP POLICY "products_update_anon" ON public.products;
DROP POLICY "products_update_authenticated" ON public.products;
DROP POLICY "authenticated_insert_warehouses" ON public.warehouses;
DROP POLICY "authenticated_select_warehouses" ON public.warehouses;
DROP POLICY "authenticated_update_warehouses" ON public.warehouses;
DROP POLICY "warehouses_select_public" ON public.warehouses;
DROP POLICY "admins can delete roles" ON public.user_roles;
DROP POLICY "admins can insert roles" ON public.user_roles;
DROP POLICY "admins can update roles" ON public.user_roles;
DROP POLICY "users can read own role" ON public.user_roles;
DROP POLICY "users can read their own role" ON public.user_roles;
DROP POLICY "authenticated_insert_stock" ON public.stock;
DROP POLICY "authenticated_select_stock" ON public.stock;
DROP POLICY "authenticated_update_stock" ON public.stock;
DROP POLICY "stock_delete_anon" ON public.stock;
DROP POLICY "stock_insert_anon" ON public.stock;
DROP POLICY "stock_select_anon" ON public.stock;
DROP POLICY "stock_update_anon" ON public.stock;
DROP POLICY "authenticated_insert_stock_issues" ON public.stock_issues;
DROP POLICY "authenticated_select_stock_issues" ON public.stock_issues;
DROP POLICY "authenticated_update_stock_issues" ON public.stock_issues;
DROP POLICY "issues_insert_anon" ON public.stock_issues;
DROP POLICY "issues_select_anon" ON public.stock_issues;
REVOKE ALL ON public.stock_receipts FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.stock_receipts TO authenticated;
ALTER TABLE public.stock_receipts ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_read ON public.stock_receipts FOR SELECT TO authenticated USING ((select inventory_private.active_role()) IN ('admin','warehouse','viewer'));
REVOKE ALL ON public.weekly_stock_issues_view FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.weekly_stock_issues_view TO authenticated;
ALTER VIEW public.weekly_stock_issues_view SET (security_invoker=true);
REVOKE ALL ON public.products FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.products TO authenticated;
ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_read ON public.products FOR SELECT TO authenticated USING ((select inventory_private.active_role()) IN ('admin','warehouse','viewer'));
GRANT INSERT,UPDATE,DELETE ON public.products TO authenticated;
CREATE POLICY admin_insert ON public.products FOR INSERT TO authenticated WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_update ON public.products FOR UPDATE TO authenticated USING ((select inventory_private.active_role())='admin') WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_delete ON public.products FOR DELETE TO authenticated USING ((select inventory_private.active_role())='admin');
REVOKE ALL ON public.warehouses FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.warehouses TO authenticated;
ALTER TABLE public.warehouses ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_read ON public.warehouses FOR SELECT TO authenticated USING ((select inventory_private.active_role()) IN ('admin','warehouse','viewer'));
GRANT INSERT,UPDATE,DELETE ON public.warehouses TO authenticated;
CREATE POLICY admin_insert ON public.warehouses FOR INSERT TO authenticated WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_update ON public.warehouses FOR UPDATE TO authenticated USING ((select inventory_private.active_role())='admin') WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_delete ON public.warehouses FOR DELETE TO authenticated USING ((select inventory_private.active_role())='admin');
REVOKE ALL ON public.weekly_stock_issues_totals FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.weekly_stock_issues_totals TO authenticated;
ALTER VIEW public.weekly_stock_issues_totals SET (security_invoker=true);
REVOKE ALL ON public.user_roles FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.user_roles TO authenticated;
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_read ON public.user_roles FOR SELECT TO authenticated USING (user_id=(select auth.uid()) OR (select inventory_private.active_role())='admin');
GRANT INSERT,UPDATE,DELETE ON public.user_roles TO authenticated;
CREATE POLICY admin_insert ON public.user_roles FOR INSERT TO authenticated WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_update ON public.user_roles FOR UPDATE TO authenticated USING ((select inventory_private.active_role())='admin') WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_delete ON public.user_roles FOR DELETE TO authenticated USING ((select inventory_private.active_role())='admin');
REVOKE ALL ON public.stock FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.stock TO authenticated;
ALTER TABLE public.stock ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_read ON public.stock FOR SELECT TO authenticated USING ((select inventory_private.active_role()) IN ('admin','warehouse','viewer'));
GRANT INSERT,UPDATE,DELETE ON public.stock TO authenticated;
CREATE POLICY admin_insert ON public.stock FOR INSERT TO authenticated WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_update ON public.stock FOR UPDATE TO authenticated USING ((select inventory_private.active_role())='admin') WITH CHECK ((select inventory_private.active_role())='admin');
CREATE POLICY admin_delete ON public.stock FOR DELETE TO authenticated USING ((select inventory_private.active_role())='admin');
REVOKE ALL ON public.stock_issues FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.stock_issues TO authenticated;
ALTER TABLE public.stock_issues ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_read ON public.stock_issues FOR SELECT TO authenticated USING ((select inventory_private.active_role()) IN ('admin','warehouse','viewer'));
REVOKE ALL ON public.warehouse_stock_view FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.warehouse_stock_view TO authenticated;
ALTER VIEW public.warehouse_stock_view SET (security_invoker=true);
REVOKE ALL ON public.stock_movements FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.stock_movements TO authenticated;
ALTER VIEW public.stock_movements SET (security_invoker=true);
NOTIFY pgrst, 'reload schema';
