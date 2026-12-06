CREATE TABLE inventory_private.restore_audit_v3(
 id uuid PRIMARY KEY, actor_id uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now(),
 backup_checksum text NOT NULL, before_backup jsonb NOT NULL
);
ALTER TABLE inventory_private.restore_audit_v3 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON inventory_private.restore_audit_v3 FROM PUBLIC,anon,authenticated;

CREATE FUNCTION inventory_private.require_backup_admin() RETURNS void
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role()='admin',false)=false THEN
 RAISE EXCEPTION 'النسخ والاستعادة متاحة للمدير الفعال فقط' USING ERRCODE='42501'; END IF;
END $$;

CREATE FUNCTION inventory_private.export_inventory_v3() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE d jsonb; counts jsonb;
BEGIN
 PERFORM inventory_private.require_backup_admin();
 -- A single SELECT uses one MVCC snapshot for all five authoritative tables.
 SELECT jsonb_build_object(
 'products',COALESCE((SELECT jsonb_agg(to_jsonb(p) ORDER BY id) FROM public.products p),'[]'::jsonb),
 'warehouses',COALESCE((SELECT jsonb_agg(to_jsonb(w) ORDER BY id) FROM public.warehouses w),'[]'::jsonb),
 'stock',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY id) FROM public.stock s),'[]'::jsonb),
 'stock_receipts',COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM public.stock_receipts r),'[]'::jsonb),
 'stock_issues',COALESCE((SELECT jsonb_agg(to_jsonb(i) ORDER BY id) FROM public.stock_issues i),'[]'::jsonb)) INTO d;
 SELECT jsonb_object_agg(key,jsonb_array_length(value)) INTO counts FROM jsonb_each(d);
 RETURN jsonb_build_object('backup_version',3,'source','Sumer Rest Inventory',
 'project_ref','zplrwgngaoyqyuvklnlq','scope','inventory_data','created_at',statement_timestamp(),
 'counts',counts,'checksum',encode(sha256(convert_to(d::text,'UTF8')),'hex'),'data',d);
END $$;

CREATE FUNCTION inventory_private.validate_inventory_v3(p_backup jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE tab text; suffix text:=replace(gen_random_uuid()::text,'-',''); tables jsonb:='{}';
 name text; bad bigint; row_count bigint; checksum text; types text[]:=ARRAY['products','warehouses','stock','stock_receipts','stock_issues'];
BEGIN
 PERFORM inventory_private.require_backup_admin();
 IF p_backup->>'backup_version' IS DISTINCT FROM '3' OR p_backup->>'scope' IS DISTINCT FROM 'inventory_data'
 OR p_backup->>'project_ref' IS DISTINCT FROM 'zplrwgngaoyqyuvklnlq' OR jsonb_typeof(p_backup->'data') IS DISTINCT FROM 'object'
 OR jsonb_typeof(p_backup->'counts') IS DISTINCT FROM 'object' THEN
 RAISE EXCEPTION 'الاستعادة تتطلب نسخة V3 كاملة من مشروع المخزن نفسه' USING ERRCODE='22023'; END IF;
 checksum:=encode(sha256(convert_to((p_backup->'data')::text,'UTF8')),'hex');
 IF p_backup->>'checksum' IS DISTINCT FROM checksum THEN RAISE EXCEPTION 'بصمة النسخة غير مطابقة؛ الملف تغير أو لم يكتمل' USING ERRCODE='22023'; END IF;
 IF (SELECT count(*) FROM jsonb_object_keys(p_backup->'data'))<>5 THEN RAISE EXCEPTION 'جداول النسخة غير مطابقة' USING ERRCODE='22023'; END IF;
 FOREACH tab IN ARRAY types LOOP
   IF jsonb_typeof(p_backup->'data'->tab) IS DISTINCT FROM 'array' OR
      p_backup->'counts'->tab IS DISTINCT FROM to_jsonb(jsonb_array_length(p_backup->'data'->tab)) THEN
     RAISE EXCEPTION 'عدد السجلات غير مطابق في %',tab USING ERRCODE='22023'; END IF;
   name:='backup_check_'||tab||'_'||suffix;
   tables:=tables||jsonb_build_object(tab,name);
   -- LIKE copies column/check/unique constraints but not triggers; no inventory writes.
   EXECUTE format('CREATE TEMP TABLE %I (LIKE public.%I INCLUDING CONSTRAINTS INCLUDING INDEXES) ON COMMIT DROP',name,tab);
   EXECUTE format('INSERT INTO pg_temp.%I SELECT * FROM jsonb_populate_recordset(NULL::public.%I,$1)',name,tab) USING p_backup->'data'->tab;
 END LOOP;
 FOREACH tab IN ARRAY ARRAY['stock','stock_receipts','stock_issues'] LOOP
   EXECUTE format('SELECT count(*) FROM pg_temp.%I s LEFT JOIN pg_temp.%I p ON p.id=s.product_id LEFT JOIN pg_temp.%I w ON w.id=s.warehouse_id WHERE p.id IS NULL OR w.id IS NULL',tables->>tab,tables->>'products',tables->>'warehouses') INTO bad;
   IF bad>0 THEN RAISE EXCEPTION 'مراجع أصناف أو مخازن مفقودة في %',tab USING ERRCODE='22023'; END IF;
   EXECUTE format('SELECT count(*) FROM pg_temp.%I WHERE quantity::text IN (''NaN'',''Infinity'',''-Infinity'') OR quantity<0',tables->>tab) INTO bad;
   IF bad>0 THEN RAISE EXCEPTION 'كميات غير صالحة في %',tab USING ERRCODE='22023'; END IF;
 END LOOP;
 FOREACH tab IN ARRAY ARRAY['stock_receipts','stock_issues'] LOOP
   EXECUTE format('SELECT count(*) FROM pg_temp.%I s LEFT JOIN auth.users u ON u.id=s.%I WHERE s.%I IS NOT NULL AND u.id IS NULL',tables->>tab,CASE WHEN tab='stock_receipts' THEN 'received_by' ELSE 'issued_by' END,CASE WHEN tab='stock_receipts' THEN 'received_by' ELSE 'issued_by' END) INTO bad;
   IF bad>0 THEN RAISE EXCEPTION 'حسابات مرتبطة بالحركات غير موجودة في النظام' USING ERRCODE='22023'; END IF;
 END LOOP;
 FOREACH tab IN ARRAY types LOOP EXECUTE format('DROP TABLE pg_temp.%I',tables->>tab); END LOOP;
 RETURN p_backup->'counts';
END $$;

CREATE FUNCTION inventory_private.preview_inventory_restore_v3(p_backup jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE counts jsonb; current_backup jsonb;
BEGIN
 PERFORM inventory_private.require_backup_admin();
 counts:=inventory_private.validate_inventory_v3(p_backup);
 current_backup:=inventory_private.export_inventory_v3();
 RETURN jsonb_build_object('valid',true,'backup_counts',counts,'current_counts',current_backup->'counts',
 'expected_hash',current_backup->>'checksum','backup_checksum',p_backup->>'checksum');
END $$;

CREATE FUNCTION inventory_private.restore_inventory_v3(p_backup jsonb,p_expected_hash text,p_request_id uuid,p_confirmation text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE previous jsonb; log inventory_private.restore_audit_v3%ROWTYPE; tr record; triggers jsonb:='[]'; t jsonb;
 counts jsonb; tab text; current_hash text;
BEGIN
 PERFORM inventory_private.require_backup_admin();
 IF p_confirmation IS DISTINCT FROM 'استعادة' OR p_request_id IS NULL THEN RAISE EXCEPTION 'تأكيد الاستعادة مطلوب' USING ERRCODE='22023'; END IF;
 -- Serialize restores and their retries. Inventory table locks also block all concurrent edits.
 PERFORM pg_advisory_xact_lock(hashtextextended('sumer-inventory-restore-v3',0));
 SELECT * INTO log FROM inventory_private.restore_audit_v3 WHERE id=p_request_id;
 IF FOUND THEN
   IF log.actor_id IS DISTINCT FROM auth.uid() OR log.backup_checksum IS DISTINCT FROM p_backup->>'checksum' THEN
   RAISE EXCEPTION 'رقم الاستعادة مستخدم لطلب مختلف' USING ERRCODE='22023'; END IF;
   RETURN jsonb_build_object('success',true,'replayed',true,'restore_id',log.id);
 END IF;
 LOCK TABLE public.products,public.warehouses,public.stock,public.stock_receipts,public.stock_issues IN ACCESS EXCLUSIVE MODE;
 IF EXISTS(SELECT 1 FROM pg_constraint WHERE contype='f' AND confdeltype='c'
   AND confrelid IN ('public.products'::regclass,'public.warehouses'::regclass,'public.stock'::regclass,'public.stock_receipts'::regclass,'public.stock_issues'::regclass)
   AND conrelid NOT IN ('public.products'::regclass,'public.warehouses'::regclass,'public.stock'::regclass,'public.stock_receipts'::regclass,'public.stock_issues'::regclass)) THEN
 RAISE EXCEPTION 'توجد جداول إضافية مرتبطة بالمخزن. تتطلب الاستعادة مراجعة توافق هذه الجداول' USING ERRCODE='22023'; END IF;
 counts:=inventory_private.validate_inventory_v3(p_backup);
 previous:=inventory_private.export_inventory_v3();
 IF p_expected_hash IS DISTINCT FROM previous->>'checksum' THEN
 RAISE EXCEPTION 'تغيرت بيانات المخزن بعد المعاينة. أعد المعاينة قبل الاستعادة' USING ERRCODE='40001'; END IF;
 INSERT INTO inventory_private.restore_audit_v3(id,actor_id,backup_checksum,before_backup)
 VALUES(p_request_id,auth.uid(),p_backup->>'checksum',previous);
 -- Preserve original trigger modes; restored history must not resend old Telegram notifications.
 FOR tr IN SELECT c.relname,t.tgname,t.tgenabled FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname='public' AND c.relname IN ('products','warehouses','stock','stock_receipts','stock_issues') AND NOT t.tgisinternal AND t.tgenabled<>'D' LOOP
   triggers:=triggers||jsonb_build_array(jsonb_build_object('table',tr.relname,'name',tr.tgname,'mode',tr.tgenabled));
   EXECUTE format('ALTER TABLE public.%I DISABLE TRIGGER %I',tr.relname,tr.tgname);
 END LOOP;
 DELETE FROM public.stock_issues; DELETE FROM public.stock_receipts; DELETE FROM public.stock;
 DELETE FROM public.products; DELETE FROM public.warehouses;
 FOREACH tab IN ARRAY ARRAY['products','warehouses','stock','stock_receipts','stock_issues'] LOOP
   EXECUTE format('INSERT INTO public.%I SELECT * FROM jsonb_populate_recordset(NULL::public.%I,$1)',tab,tab) USING p_backup->'data'->tab;
 END LOOP;
 FOR t IN SELECT value FROM jsonb_array_elements(triggers) LOOP
   EXECUTE format('ALTER TABLE public.%I ENABLE %s TRIGGER %I',t->>'table',CASE t->>'mode' WHEN 'A' THEN 'ALWAYS' WHEN 'R' THEN 'REPLICA' ELSE '' END,t->>'name');
 END LOOP;
 current_hash:=inventory_private.export_inventory_v3()->>'checksum';
 IF current_hash IS DISTINCT FROM p_backup->>'checksum' THEN RAISE EXCEPTION 'فشل التحقق بعد الاستعادة؛ أُلغيت العملية'; END IF;
 RETURN jsonb_build_object('success',true,'replayed',false,'restore_id',p_request_id,'counts',counts);
END $$;

CREATE FUNCTION inventory_private.restore_history_v3(p_restore_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb;
BEGIN
 PERFORM inventory_private.require_backup_admin();
 IF p_restore_id IS NOT NULL THEN
   SELECT before_backup INTO result FROM inventory_private.restore_audit_v3 WHERE id=p_restore_id;
   IF result IS NULL THEN RAISE EXCEPTION 'نسخة ما قبل الاستعادة غير موجودة'; END IF;
 ELSE
   SELECT COALESCE(jsonb_agg(to_jsonb(x) ORDER BY created_at DESC),'[]') INTO result
   FROM (SELECT id,created_at,actor_id FROM inventory_private.restore_audit_v3 ORDER BY created_at DESC LIMIT 10)x;
 END IF;
 RETURN result;
END $$;

CREATE FUNCTION public.export_inventory_v3() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.export_inventory_v3() $$;
CREATE FUNCTION public.preview_inventory_restore_v3(p_backup jsonb) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.preview_inventory_restore_v3(p_backup) $$;
CREATE FUNCTION public.restore_inventory_v3(p_backup jsonb,p_expected_hash text,p_request_id uuid,p_confirmation text) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.restore_inventory_v3(p_backup,p_expected_hash,p_request_id,p_confirmation) $$;
CREATE FUNCTION public.restore_history_v3(p_restore_id uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.restore_history_v3(p_restore_id) $$;
REVOKE ALL ON FUNCTION inventory_private.require_backup_admin(),inventory_private.export_inventory_v3(),inventory_private.validate_inventory_v3(jsonb),inventory_private.preview_inventory_restore_v3(jsonb),inventory_private.restore_inventory_v3(jsonb,text,uuid,text),inventory_private.restore_history_v3(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION inventory_private.require_backup_admin(),inventory_private.export_inventory_v3(),inventory_private.preview_inventory_restore_v3(jsonb),inventory_private.restore_inventory_v3(jsonb,text,uuid,text),inventory_private.restore_history_v3(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.export_inventory_v3(),public.preview_inventory_restore_v3(jsonb),public.restore_inventory_v3(jsonb,text,uuid,text),public.restore_history_v3(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.export_inventory_v3(),public.preview_inventory_restore_v3(jsonb),public.restore_inventory_v3(jsonb,text,uuid,text),public.restore_history_v3(uuid) TO authenticated;
NOTIFY pgrst,'reload schema';
