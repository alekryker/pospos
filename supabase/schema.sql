-- =====================================================================
-- POS247 · ฐานข้อมูลบน Supabase
-- ทุกอย่างอยู่ใน schema "pos" แยกจากตารางเดิมของโปรเจกต์ (public ไม่ถูกแตะ)
-- วิธีใช้: SQL Editor → วางไฟล์นี้ทั้งหมด → Run (รันซ้ำได้ ข้อมูลไม่หาย)
-- หลังรัน: Project Settings → Data API → Exposed schemas → เพิ่ม "pos"
-- เพิ่มบัญชีร้านเป็นสมาชิก:  insert into pos.members(user_id) select id from auth.users where email = 'อีเมลร้าน';
-- =====================================================================

create schema if not exists pos;
grant usage on schema pos to anon, authenticated, service_role;
create extension if not exists pg_net;

-- ---------- สมาชิก: เฉพาะบัญชีที่อยู่ในตารางนี้เข้าถึงข้อมูล POS ได้ ----------
create table if not exists pos.members (
  user_id uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz default now()
);
create or replace function pos.is_member() returns boolean
language sql stable security definer set search_path = pos as $$
  select exists (select 1 from pos.members where user_id = auth.uid());
$$;

-- ---------- ตาราง ----------
create table if not exists pos.products (
  id text primary key, name text not null, category text default '',
  price numeric default 0, cost numeric default 0, stock numeric default 0, low numeric default 0,
  image text default '', active boolean default true, sort int default 0, updated_at timestamptz default now()
);
create table if not exists pos.staff (
  id text primary key, name text not null, role text default 'CASHIER', pin_hash text not null,
  active boolean default true, updated_at timestamptz default now()
);
create table if not exists pos.settings (
  id int primary key default 1, data jsonb default '{}'::jsonb, updated_at timestamptz default now(),
  constraint pos_settings_one_row check (id = 1)
);
insert into pos.settings (id) values (1) on conflict do nothing;
create table if not exists pos.shifts (
  id text primary key, opened_at timestamptz not null default now(), opened_by text, opening_cash numeric default 0,
  closed_at timestamptz, closed_by text, expected numeric, actual numeric, diff numeric, note text, summary jsonb
);
create unique index if not exists pos_shifts_one_open on pos.shifts ((closed_at is null)) where closed_at is null;
create table if not exists pos.sales (
  bill_no text primary key, ts timestamptz not null, day date not null, staff text, staff_id text, shift_id text, device text,
  items jsonb not null, subtotal numeric default 0, discount numeric default 0, net numeric default 0, payment text,
  paid numeric default 0, change numeric default 0, note text, status text default 'ok',
  void_reason text, void_by text, void_at timestamptz, created_at timestamptz default now()
);
create index if not exists pos_sales_day_idx on pos.sales (day);
create table if not exists pos.secrets (
  id int primary key default 1, tg_token text, tg_chat text, tg_on boolean default false,
  constraint pos_secrets_one_row check (id = 1)
);
insert into pos.secrets (id) values (1) on conflict do nothing;

-- ---------- สิทธิ์ ----------
grant select, insert, update, delete on pos.products, pos.staff, pos.settings, pos.shifts, pos.sales to authenticated;
grant select on pos.members to authenticated;
revoke all on pos.secrets from anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['products','staff','settings','shifts','sales'] loop
    execute format('alter table pos.%I enable row level security', t);
    execute format('drop policy if exists pos_members_all on pos.%I', t);
    execute format('create policy pos_members_all on pos.%I for all to authenticated using (pos.is_member()) with check (pos.is_member())', t);
  end loop;
end $$;
alter table pos.members enable row level security;
drop policy if exists pos_members_self on pos.members;
create policy pos_members_self on pos.members for select to authenticated using (user_id = auth.uid());
alter table pos.secrets enable row level security;

-- ---------- เรียลไทม์ ----------
do $$
declare t text;
begin
  foreach t in array array['products','staff','settings','shifts','sales'] loop
    begin
      execute format('alter publication supabase_realtime add table pos.%I', t);
    exception when duplicate_object then null;
    end;
  end loop;
end $$;

-- ---------- ขาย: บันทึกบิล + ตัดสต๊อก ในครั้งเดียว (ส่งซ้ำได้ ไม่ตัดซ้ำ) ----------
create or replace function pos.create_sale(s jsonb) returns jsonb
language plpgsql set search_path = pos as $$
declare it jsonb;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  insert into pos.sales (bill_no, ts, day, staff, staff_id, shift_id, device, items, subtotal, discount, net, payment, paid, change, note, status)
  values (
    s->>'billNo', to_timestamp((s->>'ts')::numeric / 1000), (s->>'day')::date,
    s->>'staff', s->>'staffId', s->>'shiftId', s->>'device', s->'items',
    (s->>'subtotal')::numeric, (s->>'discount')::numeric, (s->>'net')::numeric,
    s->>'payment', (s->>'paid')::numeric, (s->>'change')::numeric, s->>'note', 'ok')
  on conflict (bill_no) do nothing;
  if not found then return jsonb_build_object('ok', true, 'duplicate', true); end if;
  for it in select value from jsonb_array_elements(s->'items') loop
    update pos.products set stock = stock - (it->>'qty')::numeric, updated_at = now() where id = it->>'id';
  end loop;
  return jsonb_build_object('ok', true);
end $$;

create or replace function pos.void_sale(p_bill text, p_reason text, p_by text) returns jsonb
language plpgsql set search_path = pos as $$
declare s pos.sales; it jsonb;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  update pos.sales set status = 'void', void_reason = p_reason, void_by = p_by, void_at = now()
    where bill_no = p_bill and status <> 'void' returning * into s;
  if s.bill_no is null then return jsonb_build_object('ok', false, 'error', 'ไม่พบบิล หรือยกเลิกไปแล้ว'); end if;
  for it in select value from jsonb_array_elements(s.items) loop
    update pos.products set stock = stock + (it->>'qty')::numeric, updated_at = now() where id = it->>'id';
  end loop;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Telegram: ส่งจากฐานข้อมูล Token ไม่ออกไปหน้าเว็บ ----------
create or replace function pos.tg_status() returns jsonb
language sql security definer set search_path = pos as $$
  select jsonb_build_object('on', tg_on, 'chat', tg_chat, 'hasToken', coalesce(tg_token, '') <> '')
  from pos.secrets where id = 1 and pos.is_member();
$$;

create or replace function pos.set_telegram(p_on boolean, p_chat text, p_token text default null) returns jsonb
language plpgsql security definer set search_path = pos as $$
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  update pos.secrets set
    tg_on = p_on,
    tg_chat = coalesce(nullif(p_chat, ''), tg_chat),
    tg_token = case when coalesce(p_token, '') = '' then tg_token else p_token end
  where id = 1;
  return pos.tg_status();
end $$;

create or replace function pos.notify(msg text) returns jsonb
language plpgsql security definer set search_path = pos, extensions as $$
declare s pos.secrets; rid bigint;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  select * into s from pos.secrets where id = 1;
  if not coalesce(s.tg_on, false) or coalesce(s.tg_token, '') = '' or coalesce(s.tg_chat, '') = '' then
    return jsonb_build_object('ok', false, 'reason', 'off');
  end if;
  select net.http_post(
    url := 'https://api.telegram.org/bot' || s.tg_token || '/sendMessage',
    body := jsonb_build_object('chat_id', s.tg_chat, 'text', msg, 'parse_mode', 'HTML', 'disable_web_page_preview', true)
  ) into rid;
  return jsonb_build_object('ok', true, 'request_id', rid);
end $$;

create or replace function pos.tg_check(rid bigint) returns jsonb
language sql security definer set search_path = pos as $$
  select coalesce(
    (select jsonb_build_object('status', status_code, 'body', left(content, 300), 'error', error_msg)
       from net._http_response where id = rid and pos.is_member()),
    '{}'::jsonb);
$$;

revoke execute on all functions in schema pos from public, anon;
grant execute on all functions in schema pos to authenticated;

-- =====================================================================
-- บัญชีพนักงาน: เข้าด้วย "ยูส + PIN 6 หลัก" ได้เลย (ไม่ต้องใช้อีเมลร้าน)
-- ภายในสร้างเป็นผู้ใช้ Supabase อีเมล <ยูส>@slay-pos.local รหัสผ่าน = PIN
-- =====================================================================
alter table pos.staff add column if not exists username text;
alter table pos.staff add column if not exists user_id uuid references auth.users (id) on delete set null;
create unique index if not exists pos_staff_username on pos.staff (lower(username)) where username is not null;
alter table pos.members add column if not exists is_admin boolean default false;
-- ตั้งเจ้าของร้านเป็นแอดมิน (แก้อีเมลก่อนรัน):
-- update pos.members set is_admin = true where user_id in (select id from auth.users where lower(email) = 'อีเมลเจ้าของร้าน');

create or replace function pos.is_admin() returns boolean
language sql stable security definer set search_path = pos as $$
  select exists (select 1 from pos.members where user_id = auth.uid() and is_admin)
      or exists (select 1 from pos.staff where user_id = auth.uid() and role = 'ADMIN' and active);
$$;

create or replace function pos._create_login(p_username text, p_name text, p_role text, p_pin text) returns jsonb
language plpgsql security definer set search_path = pos, extensions as $$
declare
  uid uuid := gen_random_uuid();
  em text := lower(p_username) || '@slay-pos.local';
  sid text := 'u' || substr(replace(uid::text, '-', ''), 1, 12);
begin
  if p_username !~ '^[a-zA-Z0-9._-]{3,30}$' then raise exception 'ยูสใช้ได้เฉพาะ a-z 0-9 . _ - ความยาว 3-30 ตัว'; end if;
  if p_pin !~ '^[0-9]{6}$' then raise exception 'PIN ต้องเป็นตัวเลข 6 หลัก'; end if;
  if exists (select 1 from auth.users where email = em) or exists (select 1 from pos.staff where lower(username) = lower(p_username)) then
    raise exception 'ยูส % มีอยู่แล้ว', p_username;
  end if;
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change, email_change_token_new, email_change_token_current,
    phone_change, phone_change_token, reauthentication_token)
  values ('00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated', em,
    extensions.crypt(p_pin, extensions.gen_salt('bf')), now(),
    '{"provider":"email","providers":["email"]}', '{"pos_staff":true}', now(), now(),
    '', '', '', '', '', '', '', '');
  insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), uid, uid::text, jsonb_build_object('sub', uid::text, 'email', em, 'email_verified', true), 'email', now(), now(), now());
  insert into pos.members (user_id) values (uid);
  insert into pos.staff (id, name, role, pin_hash, active, username, user_id)
  values (sid, p_name, coalesce(nullif(p_role, ''), 'CASHIER'), '', true, lower(p_username), uid);
  return jsonb_build_object('ok', true, 'id', sid);
end $$;

create or replace function pos.create_staff_login(p_username text, p_name text, p_role text, p_pin text) returns jsonb
language plpgsql security definer set search_path = pos as $$
begin
  if not pos.is_admin() then raise exception 'เฉพาะแอดมินเท่านั้น'; end if;
  return pos._create_login(p_username, p_name, p_role, p_pin);
end $$;

create or replace function pos.set_staff_pin(p_staff text, p_pin text) returns jsonb
language plpgsql security definer set search_path = pos, extensions as $$
begin
  if not pos.is_admin() then raise exception 'เฉพาะแอดมินเท่านั้น'; end if;
  if p_pin !~ '^[0-9]{6}$' then raise exception 'PIN ต้องเป็นตัวเลข 6 หลัก'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_pin, extensions.gen_salt('bf')), updated_at = now()
   where id = (select user_id from pos.staff where id = p_staff);
  return jsonb_build_object('ok', true);
end $$;

create or replace function pos.set_staff_active(p_staff text, p_active boolean) returns jsonb
language plpgsql security definer set search_path = pos as $$
begin
  if not pos.is_admin() then raise exception 'เฉพาะแอดมินเท่านั้น'; end if;
  update pos.staff set active = p_active, updated_at = now() where id = p_staff;
  update auth.users set banned_until = case when p_active then null else now() + interval '100 years' end
   where id = (select user_id from pos.staff where id = p_staff);
  return jsonb_build_object('ok', true);
end $$;

revoke execute on all functions in schema pos from public, anon;
grant execute on all functions in schema pos to authenticated;
revoke execute on function pos._create_login(text, text, text, text) from authenticated;

-- สร้างพนักงานจาก SQL Editor (ตั้ง PIN เองก่อนรัน อย่าใส่ PIN จริงไว้ในไฟล์นี้):
-- select pos._create_login('ยูส', 'ชื่อ', 'CASHIER', 'PIN 6 หลัก');
-- ===== Telegram 2 กลุ่ม: แอดมิน + พนักงาน (ใช้บอทตัวเดียวกัน) =====
alter table pos.secrets add column if not exists tg_staff_chat text;
alter table pos.secrets add column if not exists tg_staff_on boolean default false;

create or replace function pos.tg_status() returns jsonb
language sql security definer set search_path = pos as $$
  select jsonb_build_object('on', tg_on, 'chat', tg_chat, 'hasToken', coalesce(tg_token, '') <> '',
                            'staffOn', coalesce(tg_staff_on, false), 'staffChat', tg_staff_chat)
  from pos.secrets where id = 1 and pos.is_member();
$$;

drop function if exists pos.set_telegram(boolean, text, text);
create or replace function pos.set_telegram(p_on boolean, p_chat text, p_token text default null,
                                            p_staff_on boolean default null, p_staff_chat text default null) returns jsonb
language plpgsql security definer set search_path = pos as $$
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  update pos.secrets set
    tg_on = p_on,
    tg_chat = coalesce(nullif(p_chat, ''), tg_chat),
    tg_token = case when coalesce(p_token, '') = '' then tg_token else p_token end,
    tg_staff_on = coalesce(p_staff_on, tg_staff_on),
    tg_staff_chat = case when p_staff_chat is null then tg_staff_chat else nullif(p_staff_chat, '') end
  where id = 1;
  return pos.tg_status();
end $$;

drop function if exists pos.notify(text);
create or replace function pos.notify(msg text, ch text default 'admin') returns jsonb
language plpgsql security definer set search_path = pos, extensions as $$
declare s pos.secrets; rid bigint; target text; enabled boolean;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  select * into s from pos.secrets where id = 1;
  if ch = 'staff' then target := s.tg_staff_chat; enabled := coalesce(s.tg_staff_on, false);
  else target := s.tg_chat; enabled := coalesce(s.tg_on, false); end if;
  if not enabled or coalesce(s.tg_token, '') = '' or coalesce(target, '') = '' then
    return jsonb_build_object('ok', false, 'reason', 'off');
  end if;
  select net.http_post(
    url := 'https://api.telegram.org/bot' || s.tg_token || '/sendMessage',
    body := jsonb_build_object('chat_id', target, 'text', msg, 'parse_mode', 'HTML', 'disable_web_page_preview', true)
  ) into rid;
  return jsonb_build_object('ok', true, 'request_id', rid);
end $$;

revoke execute on all functions in schema pos from public, anon;
grant execute on all functions in schema pos to authenticated;
revoke execute on function pos._create_login(text, text, text, text) from authenticated;

-- ===== ลบพนักงาน (แอดมินเท่านั้น) · ประวัติการขายยังอยู่ เพราะบิลเก็บชื่อพนักงานเป็นข้อความ =====
create or replace function pos.delete_staff(p_staff text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare s pos.staff;
begin
  if not pos.is_admin() then raise exception 'เฉพาะแอดมินเท่านั้น'; end if;
  select * into s from pos.staff where id = p_staff;
  if not found then raise exception 'ไม่พบพนักงาน'; end if;
  if s.user_id = auth.uid() then raise exception 'ลบบัญชีที่กำลังใช้อยู่ไม่ได้'; end if;
  if s.role = 'ADMIN' and s.active and not exists (select 1 from pos.staff where role = 'ADMIN' and active and id <> p_staff) then
    raise exception 'ต้องมีแอดมินที่ใช้งานอยู่อย่างน้อย 1 คน';
  end if;
  delete from pos.staff where id = p_staff;
  -- ลบบัญชีเข้าระบบเฉพาะที่ POS สร้างเอง (ยูส@slay-pos.local) ไม่แตะบัญชีอื่นของโปรเจกต์
  if s.user_id is not null then
    delete from auth.users where id = s.user_id and email like '%@slay-pos.local' and raw_user_meta_data->>'pos_staff' = 'true';
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function pos.delete_staff(text) from public, anon;
grant execute on function pos.delete_staff(text) to authenticated;

-- ===== รูปสินค้า: เก็บใน Storage bucket pos-products (อ่านได้สาธารณะ เขียนได้เฉพาะสมาชิก POS) =====
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pos-products', 'pos-products', true, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;
drop policy if exists "pos products upload" on storage.objects;
create policy "pos products upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'pos-products' and pos.is_member());
notify pgrst, 'reload schema';

-- ===== ใบรายการสินค้าจากพนักงาน: เครื่องแอดมินจองบิลก่อนพิมพ์ (กันพิมพ์ซ้ำหลายเครื่อง) =====
alter table pos.sales add column if not exists slip_at timestamptz;
create index if not exists pos_sales_slip_pending on pos.sales (ts) where slip_at is null;
create or replace function pos.claim_slip(p_bill text, p_on boolean default true) returns boolean
language plpgsql security definer set search_path = pos as $$
begin
  if not pos.is_admin() then raise exception 'เฉพาะแอดมินเท่านั้น'; end if;
  if p_on then
    update pos.sales set slip_at = now() where bill_no = p_bill and slip_at is null;
  else
    update pos.sales set slip_at = null where bill_no = p_bill;
  end if;
  return found;
end $$;
revoke execute on function pos.claim_slip(text, boolean) from public, anon;
grant execute on function pos.claim_slip(text, boolean) to authenticated;
notify pgrst, 'reload schema';
-- ===== สั่งอาหารจาก QR ที่โต๊ะ (ลูกค้าไม่ต้องล็อกอิน) =====
alter table pos.products add column if not exists name_en text default '';
alter table pos.products add column if not exists featured boolean default false;

create table if not exists pos.orders (
  id bigint generated always as identity primary key,
  table_no text not null, items jsonb not null, total numeric not null default 0,
  note text default '', lang text default 'th', status text not null default 'new',
  created_at timestamptz not null default now(), handled_by text, handled_at timestamptz
);
create index if not exists pos_orders_status on pos.orders (status, created_at);
alter table pos.orders enable row level security;
drop policy if exists pos_orders_member on pos.orders;
create policy pos_orders_member on pos.orders for all to authenticated using (pos.is_member()) with check (pos.is_member());
grant select, update on pos.orders to authenticated;
do $$ begin
  begin alter publication supabase_realtime add table pos.orders; exception when duplicate_object then null; end;
end $$;

-- เมนูสาธารณะ: ไม่มีต้นทุน/สต๊อกจริง
create or replace function pos.public_menu() returns jsonb
language sql stable security definer set search_path = pos as $$
  with best as (
    select it->>'id' as id, sum((it->>'qty')::numeric) as q
    from pos.sales s, jsonb_array_elements(s.items) it
    where s.status = 'ok' and s.ts > now() - interval '30 days'
    group by 1 order by 2 desc limit 8
  )
  select jsonb_build_object(
    'shop', coalesce((select data->>'shop' from pos.settings where id = 1), ''),
    'products', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'name_en', coalesce(p.name_en, ''), 'category', coalesce(p.category, ''),
        'price', p.price, 'image', coalesce(p.image, ''), 'featured', coalesce(p.featured, false),
        'best', exists (select 1 from best b where b.id = p.id), 'soldout', p.stock <= 0
      ) order by p.sort, p.name) from pos.products p where p.active), '[]'::jsonb));
$$;

create or replace function pos.place_order(p_table text, p_items jsonb, p_note text default '', p_lang text default 'th') returns jsonb
language plpgsql security definer set search_path = pos, extensions as $$
declare it jsonb; p pos.products; q int; lines jsonb := '[]'::jsonb; tot numeric := 0; oid bigint; s pos.secrets; msg text := ''; tb text;
begin
  tb := left(regexp_replace(coalesce(p_table, ''), '[^0-9A-Za-zก-๙ _-]', '', 'g'), 20);
  if tb = '' then raise exception 'ไม่พบหมายเลขโต๊ะ'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 40 then raise exception 'รายการไม่ถูกต้อง'; end if;
  if (select count(*) from pos.orders where table_no = tb and created_at > now() - interval '2 minutes') >= 5 then
    raise exception 'สั่งถี่เกินไป กรุณารอสักครู่';
  end if;
  for it in select * from jsonb_array_elements(p_items) loop
    q := least(greatest(coalesce((it->>'qty')::int, 0), 0), 50);
    if q = 0 then continue; end if;
    select * into p from pos.products where id = it->>'id' and active;
    if not found then continue; end if;
    lines := lines || jsonb_build_object('id', p.id, 'name', p.name, 'qty', q, 'price', p.price, 'total', p.price * q);
    tot := tot + p.price * q;
    msg := msg || chr(10) || '• ' || p.name || ' x' || q;
  end loop;
  if jsonb_array_length(lines) = 0 then raise exception 'ไม่มีสินค้าที่สั่งได้'; end if;
  insert into pos.orders (table_no, items, total, note, lang) values (tb, lines, tot, left(coalesce(p_note, ''), 200), left(coalesce(p_lang, 'th'), 5))
  returning id into oid;
  select * into s from pos.secrets where id = 1;
  if coalesce(s.tg_token, '') <> '' and coalesce(s.tg_on, false) and coalesce(s.tg_chat, '') <> '' then
    perform net.http_post(url := 'https://api.telegram.org/bot' || s.tg_token || '/sendMessage',
      body := jsonb_build_object('chat_id', s.tg_chat, 'text',
        '🛎 ออเดอร์ใหม่ โต๊ะ ' || tb || ' (#' || oid || ')' || msg || chr(10) || 'รวม ' || tot || ' บาท' ||
        case when coalesce(p_note, '') <> '' then chr(10) || '📝 ' || left(p_note, 200) else '' end));
    if coalesce(s.tg_staff_on, false) and coalesce(s.tg_staff_chat, '') <> '' then
      perform net.http_post(url := 'https://api.telegram.org/bot' || s.tg_token || '/sendMessage',
        body := jsonb_build_object('chat_id', s.tg_staff_chat, 'text', '🛎 ออเดอร์ใหม่ โต๊ะ ' || tb || ' (#' || oid || ')' || msg));
    end if;
  end if;
  return jsonb_build_object('ok', true, 'id', oid, 'total', tot);
end $$;

revoke execute on function pos.public_menu() from public;
revoke execute on function pos.place_order(text, jsonb, text, text) from public;
grant execute on function pos.public_menu() to anon, authenticated;
grant execute on function pos.place_order(text, jsonb, text, text) to anon, authenticated;
notify pgrst, 'reload schema';

-- ===== หน้าสั่ง QR: แสดงเฉพาะสินค้าที่เลือก (ถ้ายังไม่เลือกเลย แสดงทั้งหมดเหมือนเดิม) =====
alter table pos.products add column if not exists qr_show boolean default false;
create or replace function pos.public_menu() returns jsonb
language sql stable security definer set search_path = pos as $$
  with best as (
    select it->>'id' as id, sum((it->>'qty')::numeric) as q
    from pos.sales s, jsonb_array_elements(s.items) it
    where s.status = 'ok' and s.ts > now() - interval '30 days'
    group by 1 order by 2 desc limit 8
  )
  select jsonb_build_object(
    'shop', coalesce((select data->>'shop' from pos.settings where id = 1), ''),
    'products', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'name_en', coalesce(p.name_en, ''), 'category', coalesce(p.category, ''),
        'price', p.price, 'image', coalesce(p.image, ''), 'featured', coalesce(p.featured, false),
        'best', exists (select 1 from best b where b.id = p.id), 'soldout', p.stock <= 0
      ) order by p.sort, p.name) from pos.products p where p.active and (p.qr_show or not exists (select 1 from pos.products z where z.qr_show and z.active))), '[]'::jsonb));
$$;

create or replace function pos.place_order(p_table text, p_items jsonb, p_note text default '', p_lang text default 'th') returns jsonb
language plpgsql security definer set search_path = pos, extensions as $$
declare it jsonb; p pos.products; q int; lines jsonb := '[]'::jsonb; tot numeric := 0; oid bigint; s pos.secrets; msg text := ''; tb text;
begin
  tb := left(regexp_replace(coalesce(p_table, ''), '[^0-9A-Za-zก-๙ _-]', '', 'g'), 20);
  if tb = '' then raise exception 'ไม่พบหมายเลขโต๊ะ'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 40 then raise exception 'รายการไม่ถูกต้อง'; end if;
  if (select count(*) from pos.orders where table_no = tb and created_at > now() - interval '2 minutes') >= 5 then
    raise exception 'สั่งถี่เกินไป กรุณารอสักครู่';
  end if;
  for it in select * from jsonb_array_elements(p_items) loop
    q := least(greatest(coalesce((it->>'qty')::int, 0), 0), 50);
    if q = 0 then continue; end if;
    select pp.* into p from pos.products pp where pp.id = it->>'id' and pp.active and (pp.qr_show or not exists (select 1 from pos.products z where z.qr_show and z.active));
    if not found then continue; end if;
    lines := lines || jsonb_build_object('id', p.id, 'name', p.name, 'qty', q, 'price', p.price, 'total', p.price * q);
    tot := tot + p.price * q;
    msg := msg || chr(10) || '• ' || p.name || ' x' || q;
  end loop;
  if jsonb_array_length(lines) = 0 then raise exception 'ไม่มีสินค้าที่สั่งได้'; end if;
  insert into pos.orders (table_no, items, total, note, lang) values (tb, lines, tot, left(coalesce(p_note, ''), 200), left(coalesce(p_lang, 'th'), 5))
  returning id into oid;
  select * into s from pos.secrets where id = 1;
  if coalesce(s.tg_token, '') <> '' and coalesce(s.tg_on, false) and coalesce(s.tg_chat, '') <> '' then
    perform net.http_post(url := 'https://api.telegram.org/bot' || s.tg_token || '/sendMessage',
      body := jsonb_build_object('chat_id', s.tg_chat, 'text',
        '🛎 ออเดอร์ใหม่ โต๊ะ ' || tb || ' (#' || oid || ')' || msg || chr(10) || 'รวม ' || tot || ' บาท' ||
        case when coalesce(p_note, '') <> '' then chr(10) || '📝 ' || left(p_note, 200) else '' end));
    if coalesce(s.tg_staff_on, false) and coalesce(s.tg_staff_chat, '') <> '' then
      perform net.http_post(url := 'https://api.telegram.org/bot' || s.tg_token || '/sendMessage',
        body := jsonb_build_object('chat_id', s.tg_staff_chat, 'text', '🛎 ออเดอร์ใหม่ โต๊ะ ' || tb || ' (#' || oid || ')' || msg));
    end if;
  end if;
  return jsonb_build_object('ok', true, 'id', oid, 'total', tot);
end $$;

notify pgrst, 'reload schema';

-- ===== หน้าสั่ง QR: เรียงหมวดตามที่ตั้งในหลังบ้าน =====
create or replace function pos.public_menu() returns jsonb
language sql stable security definer set search_path = pos as $$
  with best as (
    select it->>'id' as id, sum((it->>'qty')::numeric) as q
    from pos.sales s, jsonb_array_elements(s.items) it
    where s.status = 'ok' and s.ts > now() - interval '30 days'
    group by 1 order by 2 desc limit 8
  )
  select jsonb_build_object(
    'shop', coalesce((select data->>'shop' from pos.settings where id = 1), ''),
    'cat_order', coalesce((select data->'catOrder' from pos.settings where id = 1), '[]'::jsonb),
    'products', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'name_en', coalesce(p.name_en, ''), 'category', coalesce(p.category, ''),
        'price', p.price, 'image', coalesce(p.image, ''), 'featured', coalesce(p.featured, false),
        'best', exists (select 1 from best b where b.id = p.id), 'soldout', p.stock <= 0
      ) order by p.sort, p.name) from pos.products p where p.active and (p.qr_show or not exists (select 1 from pos.products z where z.qr_show and z.active))), '[]'::jsonb));
$$;
notify pgrst, 'reload schema';

-- ===== Beam Checkout: QR PromptPay ยืนยันยอดอัตโนมัติ (คีย์เก็บในฐานข้อมูล หน้าเว็บอ่านกลับไม่ได้) =====
create extension if not exists http with schema extensions;
alter table pos.secrets add column if not exists beam_on boolean default false;
alter table pos.secrets add column if not exists beam_env text default 'playground';
alter table pos.secrets add column if not exists beam_merchant text;
alter table pos.secrets add column if not exists beam_key text;
alter table pos.sales add column if not exists beam_charge text;
create table if not exists pos.beam_charges (charge_id text primary key, amount numeric not null, status text not null default 'PENDING', created_at timestamptz not null default now());
alter table pos.beam_charges enable row level security;

create or replace function pos.beam_status() returns jsonb
language sql stable security definer set search_path = pos as $$
  select jsonb_build_object('on', coalesce(beam_on, false) and coalesce(beam_key, '') <> '', 'enabled', coalesce(beam_on, false),
    'env', coalesce(beam_env, 'playground'), 'hasKey', coalesce(beam_key, '') <> '',
    'merchant', case when pos.is_admin() then coalesce(beam_merchant, '') else '' end)
  from pos.secrets where id = 1 and pos.is_member();
$$;

create or replace function pos.set_beam(p_on boolean, p_env text, p_merchant text, p_key text default null) returns jsonb
language plpgsql security definer set search_path = pos as $$
begin
  if not pos.is_admin() then raise exception 'เฉพาะแอดมินเท่านั้น'; end if;
  update pos.secrets set beam_on = p_on,
    beam_env = case when p_env = 'production' then 'production' else 'playground' end,
    beam_merchant = nullif(trim(coalesce(p_merchant, '')), ''),
    beam_key = case when coalesce(trim(p_key), '') = '' then beam_key else trim(p_key) end
  where id = 1;
  return pos.beam_status();
end $$;

create or replace function pos._beam_call(p_method text, p_path text, p_body text default null) returns jsonb
language plpgsql security definer set search_path = pos, extensions as $$
declare s pos.secrets; r extensions.http_response; h extensions.http_header[]; url text;
begin
  select * into s from pos.secrets where id = 1;
  if coalesce(s.beam_key, '') = '' or coalesce(s.beam_merchant, '') = '' then raise exception 'ยังไม่ได้ใส่คีย์ Beam'; end if;
  url := case when s.beam_env = 'production' then 'https://api.beamcheckout.com' else 'https://playground.api.beamcheckout.com' end || p_path;
  h := array[extensions.http_header('Authorization', 'Basic ' || replace(encode(convert_to(s.beam_merchant || ':' || s.beam_key, 'UTF8'), 'base64'), chr(10), ''))];
  if p_method = 'POST' then h := h || extensions.http_header('x-beam-idempotency-key', gen_random_uuid()::text); end if;
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '6000');
  r := extensions.http((p_method, url, h, case when p_body is null then null else 'application/json' end, p_body)::extensions.http_request);
  if r.status < 200 or r.status >= 300 then raise exception 'Beam ตอบกลับผิดพลาด (%) %', r.status, left(coalesce(r.content, ''), 200); end if;
  return r.content::jsonb;
end $$;

create or replace function pos.beam_create(p_amount numeric) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare r jsonb; ref text := 'POS-' || replace(gen_random_uuid()::text, '-', ''); exp timestamptz := now() + interval '10 minutes';
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  if not exists (select 1 from pos.secrets where id = 1 and beam_on) then raise exception 'ยังไม่ได้เปิดใช้ Beam'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 1000000 then raise exception 'ยอดเงินไม่ถูกต้อง'; end if;
  r := pos._beam_call('POST', '/api/v1/charges', jsonb_build_object(
    'amount', round(p_amount * 100)::bigint, 'currency', 'THB', 'referenceId', ref, 'returnUrl', 'https://alekryker.github.io/pospos/',
    'paymentMethod', jsonb_build_object('paymentMethodType', 'QR_PROMPT_PAY',
      'qrPromptPay', jsonb_build_object('expiryTime', to_char(exp at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))))::text);
  if coalesce(r->>'chargeId', '') = '' or coalesce(r->'encodedImage'->>'imageBase64Encoded', '') = '' then raise exception 'Beam ไม่ส่ง QR กลับมา'; end if;
  insert into pos.beam_charges (charge_id, amount) values (r->>'chargeId', round(p_amount, 2));
  return jsonb_build_object('chargeId', r->>'chargeId', 'image', r->'encodedImage'->>'imageBase64Encoded', 'expires', extract(epoch from exp) * 1000);
end $$;

create or replace function pos.beam_check(p_charge text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare c pos.beam_charges; r jsonb; st text;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  select * into c from pos.beam_charges where charge_id = p_charge;
  if not found then raise exception 'ไม่พบรายการชำระ'; end if;
  if c.status <> 'PENDING' then return jsonb_build_object('status', c.status); end if;
  r := pos._beam_call('GET', '/api/v1/charges/' || c.charge_id);
  st := coalesce(r->>'status', 'PENDING');
  if st = 'SUCCEEDED' and (r->>'amount')::numeric <> round(c.amount * 100) then st := 'FAILED'; end if;
  if st <> 'PENDING' then update pos.beam_charges set status = st where charge_id = p_charge; end if;
  return jsonb_build_object('status', st);
end $$;

revoke execute on function pos._beam_call(text, text, text) from public, anon, authenticated;
revoke execute on function pos.beam_status(), pos.set_beam(boolean, text, text, text), pos.beam_create(numeric), pos.beam_check(text) from public, anon;
grant execute on function pos.beam_status(), pos.set_beam(boolean, text, text, text), pos.beam_create(numeric), pos.beam_check(text) to authenticated;

create or replace function pos.create_sale(s jsonb) returns jsonb
language plpgsql set search_path = pos as $$
declare it jsonb;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  insert into pos.sales (bill_no, ts, day, staff, staff_id, shift_id, device, items, subtotal, discount, net, payment, paid, change, note, status, beam_charge)
  values (
    s->>'billNo', to_timestamp((s->>'ts')::numeric / 1000), (s->>'day')::date,
    s->>'staff', s->>'staffId', s->>'shiftId', s->>'device', s->'items',
    (s->>'subtotal')::numeric, (s->>'discount')::numeric, (s->>'net')::numeric,
    s->>'payment', (s->>'paid')::numeric, (s->>'change')::numeric, s->>'note', 'ok', s->>'beamCharge')
  on conflict (bill_no) do nothing;
  if not found then return jsonb_build_object('ok', true, 'duplicate', true); end if;
  for it in select value from jsonb_array_elements(s->'items') loop
    update pos.products set stock = stock - (it->>'qty')::numeric, updated_at = now() where id = it->>'id';
  end loop;
  return jsonb_build_object('ok', true);
end $$;
notify pgrst, 'reload schema';

-- ===== ฝากเหล้า: บันทึกขวดที่ลูกค้าฝากไว้ ปริมาณคงเหลือ (%) สถานะ และผู้ดูแลรายการ =====
create table if not exists pos.deposits (
  id text primary key,
  no bigint generated always as identity,
  customer text not null, phone text default '',
  items jsonb not null default '[]'::jsonb,          -- [{k,id,name,image,level,qty}] level = % คงเหลือ 0-100
  note text default '', status text not null default 'active',   -- active = ฝากอยู่ · done = รับคืนแล้ว
  expires date,
  created_at timestamptz not null default now(), created_by text,
  updated_at timestamptz not null default now(), updated_by text,
  log jsonb not null default '[]'::jsonb              -- [{t,by,act,txt}]
);
create unique index if not exists pos_deposits_no on pos.deposits (no);
create index if not exists pos_deposits_status on pos.deposits (status, updated_at desc);
alter table pos.deposits enable row level security;
drop policy if exists pos_deposits_member on pos.deposits;
create policy pos_deposits_member on pos.deposits for all to authenticated using (pos.is_member()) with check (pos.is_member());
grant select, insert, update, delete on pos.deposits to authenticated;
do $$ begin
  begin alter publication supabase_realtime add table pos.deposits; exception when duplicate_object then null; end;
end $$;
notify pgrst, 'reload schema';

-- ===== รายจ่าย (กำไรสุทธิ) และสต๊อก: รับสินค้าเข้า / นับสต๊อก / ประวัติ =====
create table if not exists pos.expenses (
  id text primary key, day date not null, category text not null default '',
  amount numeric not null default 0, note text default '', by_name text,
  created_at timestamptz not null default now()
);
create index if not exists pos_expenses_day on pos.expenses (day);
create table if not exists pos.stock_moves (
  id text primary key, ts timestamptz not null default now(),
  product_id text not null, product_name text default '',
  kind text not null,                       -- receive = รับเข้า · count = นับสต๊อก
  qty numeric not null default 0,           -- ส่วนที่เปลี่ยน (+/-)
  stock_before numeric default 0, stock_after numeric default 0,
  unit_cost numeric default 0, note text default '', by_name text
);
create index if not exists pos_stock_moves_ts on pos.stock_moves (ts desc);
do $$
declare t text;
begin
  foreach t in array array['expenses','stock_moves'] loop
    execute format('alter table pos.%I enable row level security', t);
    execute format('drop policy if exists pos_members_all on pos.%I', t);
    execute format('create policy pos_members_all on pos.%I for all to authenticated using (pos.is_member()) with check (pos.is_member())', t);
    execute format('grant select, insert, update, delete on pos.%I to authenticated', t);
    begin execute format('alter publication supabase_realtime add table pos.%I', t); exception when duplicate_object then null; end;
  end loop;
end $$;

-- รับเข้า (บวกสต๊อก + อัปเดตต้นทุนได้) / นับสต๊อก (ตั้งค่าตามที่นับ) ทำในครั้งเดียว ส่งซ้ำไม่ซ้ำซ้อน
create or replace function pos.stock_apply(p_moves jsonb) returns jsonb
language plpgsql set search_path = pos as $$
declare m jsonb; v_before numeric; v_after numeric; v_qty numeric; v_kind text; n int := 0;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  for m in select * from jsonb_array_elements(p_moves) loop
    if exists (select 1 from pos.stock_moves where id = m->>'id') then continue; end if;
    v_kind := m->>'kind';
    select stock into v_before from pos.products where id = m->>'productId' for update;
    if not found then continue; end if;
    v_before := coalesce(v_before, 0);
    if v_kind = 'receive' then
      v_qty := (m->>'qty')::numeric; v_after := v_before + v_qty;
    elsif v_kind = 'count' then
      v_after := (m->>'counted')::numeric; v_qty := v_after - v_before;
    else raise exception 'bad kind'; end if;
    update pos.products set stock = v_after, updated_at = now(),
      cost = case when v_kind = 'receive' and coalesce((m->>'setCost')::boolean, false) and coalesce((m->>'unitCost')::numeric, 0) > 0
                  then (m->>'unitCost')::numeric else cost end
      where id = m->>'productId';
    insert into pos.stock_moves (id, ts, product_id, product_name, kind, qty, stock_before, stock_after, unit_cost, note, by_name)
    values (m->>'id', now(), m->>'productId', coalesce(m->>'productName', ''), v_kind, v_qty, v_before, v_after,
            coalesce((m->>'unitCost')::numeric, 0), coalesce(m->>'note', ''), m->>'by');
    n := n + 1;
  end loop;
  return jsonb_build_object('ok', true, 'applied', n);
end $$;
revoke execute on function pos.stock_apply(jsonb) from public, anon;
grant execute on function pos.stock_apply(jsonb) to authenticated;
notify pgrst, 'reload schema';

-- =====================================================================
-- ลงเวลาทำงาน + ค่าแรง (Staff Attendance & Payroll)
-- ทุกอย่างเข้าถึงผ่านฟังก์ชัน att_* เท่านั้น (ตารางปิดสิทธิ์ตรง) ฟังก์ชันตรวจ: สมาชิกร้าน + พนักงานตัวจริง
-- (PIN หรือบัญชีล็อกอินส่วนตัว) + สิทธิ์ผู้จัดการ เวลาทั้งหมดใช้เวลาเซิร์ฟเวอร์ โซน Asia/Bangkok
-- เปิดใช้จากหลังบ้าน (ค่าเริ่มต้น: ปิด) จึงไม่กระทบระบบเดิมจนกว่าเจ้าของร้านจะเปิด
-- =====================================================================
create table if not exists pos.att_config (
  id int primary key default 1, cfg jsonb not null default '{}'::jsonb, updated_at timestamptz default now(),
  constraint att_config_one check (id = 1)
);
insert into pos.att_config (id) values (1) on conflict do nothing;

create table if not exists pos.att_profiles (
  staff_id text primary key, job text not null default '',
  pay_type text not null default 'hourly' check (pay_type in ('daily', 'hourly', 'monthly')),
  rate numeric not null default 0 check (rate >= 0), ot_mult numeric, break_min int not null default 0,
  is_manager boolean not null default false, exempt boolean not null default false, updated_at timestamptz default now()
);
create table if not exists pos.att_plans (
  id text primary key, staff_id text not null, day date not null,
  kind text not null default 'work' check (kind in ('work', 'off', 'leave', 'holiday')),
  start_t time, end_t time, job text default '', break_min int, note text default '',
  created_by text, created_at timestamptz default now(), unique (staff_id, day)
);
create index if not exists att_plans_day on pos.att_plans (day);
create table if not exists pos.att_records (
  id text primary key, staff_id text not null, work_day date not null,
  clock_in timestamptz not null, clock_out timestamptz,
  in_lat float8, in_lng float8, in_dist numeric, in_acc numeric, out_lat float8, out_lng float8, out_dist numeric, out_acc numeric,
  device text default '', plan_id text, late_min int not null default 0, early_min int not null default 0, ot_min int not null default 0,
  ot_approved boolean not null default false, work_min int, break_min int not null default 0, note text default '',
  edited boolean not null default false, manual boolean not null default false, created_by text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  check (clock_out is null or clock_out > clock_in)
);
create unique index if not exists att_one_open on pos.att_records (staff_id) where clock_out is null;
create index if not exists att_records_day on pos.att_records (work_day);
create index if not exists att_records_staff on pos.att_records (staff_id, work_day);
create table if not exists pos.att_requests (
  id text primary key, staff_id text not null, kind text not null check (kind in ('fix_time', 'forgot', 'leave', 'ot')),
  work_day date, payload jsonb not null default '{}'::jsonb, reason text not null default '',
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  decided_by text, decided_at timestamptz, decide_note text default '', created_at timestamptz not null default now()
);
create index if not exists att_requests_status on pos.att_requests (status, created_at desc);
create table if not exists pos.att_items (
  id text primary key, staff_id text not null, day date not null,
  kind text not null check (kind in ('bonus', 'commission', 'advance', 'tip', 'service', 'deduction')),
  amount numeric not null check (amount >= 0), note text default '', created_by text, created_at timestamptz not null default now(),
  expense_id text, payroll_id text
);
create index if not exists att_items_staff on pos.att_items (staff_id, day);
create table if not exists pos.att_payroll (
  id text primary key, staff_id text not null, from_day date not null, to_day date not null, detail jsonb not null,
  gross numeric not null default 0, deductions numeric not null default 0, net numeric not null default 0, pass_through numeric not null default 0,
  status text not null default 'draft' check (status in ('draft', 'approved', 'paid')),
  created_by text, approved_by text, approved_at timestamptz, paid_by text, paid_at timestamptz, expense_id text,
  created_at timestamptz not null default now(), unique (staff_id, from_day, to_day), check (to_day >= from_day)
);
create table if not exists pos.att_audit (
  id bigint generated always as identity primary key, ts timestamptz not null default now(),
  actor_id text, actor_name text, action text not null, target text, reason text, detail jsonb
);
create table if not exists pos.att_notified (key text primary key, ts timestamptz not null default now());

do $$
declare t text;
begin
  foreach t in array array['att_config', 'att_profiles', 'att_plans', 'att_records', 'att_requests', 'att_items', 'att_payroll', 'att_audit', 'att_notified'] loop
    execute format('alter table pos.%I enable row level security', t);
    execute format('revoke all on pos.%I from anon, authenticated', t);
  end loop;
end $$;

-- ---------- ตัวช่วยภายใน ----------
create or replace function pos._att_cfg() returns jsonb
language sql stable security definer set search_path = pos as $$
  select jsonb_build_object('enabled', false, 'lat', null, 'lng', null, 'radius', 50, 'max_acc', 50, 'max_age_s', 30,
      'grace_min', 10, 'early_grace_min', 5, 'ot_after_min', 15, 'ot_mult', 1.5, 'late_deduct_per_min', 0, 'auto_ot', false,
      'absent_after_min', 30, 'forgot_after_min', 60, 'max_shift_h', 16, 'summary_hour', 6, 'enforce_sales', true)
    || coalesce((select cfg - 'notify' from pos.att_config where id = 1), '{}'::jsonb)
    || jsonb_build_object('notify', jsonb_build_object('in', true, 'out', true, 'late', true, 'absent', true, 'forgot', true, 'request', true, 'summary', true)
         || coalesce((select cfg -> 'notify' from pos.att_config where id = 1), '{}'::jsonb));
$$;
create or replace function pos._att_today() returns date language sql stable as $$ select (now() at time zone 'Asia/Bangkok')::date $$;
create or replace function pos._att_id() returns text language sql volatile as $$ select substr(md5(random()::text || clock_timestamp()::text), 1, 12) $$;
create or replace function pos._att_esc(t text) returns text language sql immutable as $$ select replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;') $$;
create or replace function pos._att_hhmm(t timestamptz) returns text language sql stable as $$ select to_char(t at time zone 'Asia/Bangkok', 'HH24:MI') $$;
create or replace function pos._att_dist(lat1 float8, lng1 float8, lat2 float8, lng2 float8) returns float8
language sql immutable as $$
  select 2 * 6371000 * asin(least(1, sqrt(power(sin(radians(lat2 - lat1) / 2), 2) + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)))) $$;
create or replace function pos._att_win(p pos.att_plans, out s timestamptz, out e timestamptz) language sql stable as $$
  select ((p.day + p.start_t)::timestamp at time zone 'Asia/Bangkok'),
         ((p.day + p.end_t + case when p.end_t <= p.start_t then interval '1 day' else interval '0' end)::timestamp at time zone 'Asia/Bangkok') $$;

-- ผู้กระทำ: ตรวจว่าเป็นพนักงานตัวจริง (บัญชีล็อกอินส่วนตัว หรือ PIN) และอ่านสิทธิ์
create or replace function pos._att_who(p_staff text, p_pin text, out sid text, out sname text, out srole text, out is_mgr boolean, out is_exempt boolean, out job text)
language plpgsql security definer set search_path = pos as $$
declare s pos.staff; pr pos.att_profiles;
begin
  if not pos.is_member() then raise exception 'ไม่ได้รับอนุญาต'; end if;
  select * into s from pos.staff where id = p_staff and active;
  if not found then raise exception 'ไม่พบพนักงาน หรือบัญชีถูกปิดใช้งาน'; end if;
  if s.user_id is not null then
    if auth.uid() is distinct from s.user_id then raise exception 'บัญชีที่ล็อกอินไม่ตรงกับพนักงานนี้'; end if;
  elsif coalesce(s.pin_hash, '') = '' or s.pin_hash is distinct from coalesce(p_pin, '') then
    raise exception 'PIN ไม่ถูกต้อง';
  end if;
  select * into pr from pos.att_profiles where staff_id = s.id;
  sid := s.id; sname := s.name; srole := s.role;
  is_mgr := s.role = 'ADMIN' or coalesce(pr.is_manager, false);
  is_exempt := s.role = 'ADMIN' or coalesce(pr.exempt, false);
  job := coalesce(pr.job, '');
end $$;
create or replace function pos._att_mgr(p_staff text, p_pin text, out sid text, out sname text) language plpgsql security definer set search_path = pos as $$
declare w record;
begin
  select * into w from pos._att_who(p_staff, p_pin);
  if not w.is_mgr then raise exception 'ต้องเป็นเจ้าของร้านหรือผู้จัดการที่ได้รับสิทธิ์'; end if;
  sid := w.sid; sname := w.sname;
end $$;
create or replace function pos._att_audit(p_actor text, p_name text, p_action text, p_target text, p_reason text, p_detail jsonb default null) returns void
language sql security definer set search_path = pos as $$
  insert into pos.att_audit (actor_id, actor_name, action, target, reason, detail) values (p_actor, p_name, p_action, p_target, p_reason, p_detail) $$;
create or replace function pos._att_need_reason(p_reason text) returns void language plpgsql as $$
begin if length(btrim(coalesce(p_reason, ''))) < 3 then raise exception 'ต้องระบุเหตุผล'; end if; end $$;
-- แจ้ง Telegram (กลุ่มแอดมิน) ตามที่เปิดไว้ในหลังบ้าน ส่งไม่ได้ก็ไม่ทำให้การลงเวลาล้ม
create or replace function pos._att_tg(p_type text, p_msg text) returns void language plpgsql security definer set search_path = pos as $$
begin
  if coalesce((pos._att_cfg() -> 'notify' ->> p_type)::boolean, true) then
    begin perform pos.notify(p_msg, 'admin'); exception when others then null; end;
  end if;
end $$;

-- หากะที่ตรงกับเวลาเข้า (วันนี้/เมื่อวานข้ามคืน) เลือกกะที่เริ่มใกล้เวลาเข้าที่สุด
create or replace function pos._att_match_plan(p_staff text, p_at timestamptz) returns pos.att_plans
language plpgsql stable security definer set search_path = pos as $$
declare p pos.att_plans; best pos.att_plans; bd numeric := 1e12; d numeric; w record; dd date := (p_at at time zone 'Asia/Bangkok')::date;
begin
  for p in select * from pos.att_plans where staff_id = p_staff and kind = 'work' and start_t is not null and end_t is not null and day between dd - 1 and dd + 1 loop
    select * into w from pos._att_win(p);
    if p_at >= w.s - interval '4 hours' and p_at <= w.e + interval '2 hours' then
      d := abs(extract(epoch from (p_at - w.s)));
      if d < bd then bd := d; best := p; end if;
    end if;
  end loop;
  return best;
end $$;

-- คำนวณสาย/ออกก่อน/OT/ชั่วโมงทำงาน ของบันทึกหนึ่งรายการ
create or replace function pos._att_calc(rid text) returns void language plpgsql security definer set search_path = pos as $$
declare r pos.att_records; pl pos.att_plans; pr pos.att_profiles; c jsonb := pos._att_cfg(); w record;
  late int := 0; early int := 0; ot int := 0; raw int; brk int;
begin
  select * into r from pos.att_records where id = rid;
  if not found then return; end if;
  if r.plan_id is not null then select * into pl from pos.att_plans where id = r.plan_id; end if;
  if pl.id is not null and pl.kind = 'work' and pl.start_t is not null and pl.end_t is not null then
    select * into w from pos._att_win(pl);
    late := greatest(0, floor(extract(epoch from (r.clock_in - w.s)) / 60)::int);
    if late <= (c ->> 'grace_min')::int then late := 0; end if;
    if r.clock_out is not null then
      early := greatest(0, ceil(extract(epoch from (w.e - r.clock_out)) / 60)::int);
      if early <= (c ->> 'early_grace_min')::int then early := 0; end if;
      ot := greatest(0, floor(extract(epoch from (r.clock_out - w.e)) / 60)::int);
      if ot < (c ->> 'ot_after_min')::int then ot := 0; end if;
    end if;
  end if;
  select * into pr from pos.att_profiles where staff_id = r.staff_id;
  brk := coalesce(pl.break_min, pr.break_min, 0);
  if r.clock_out is not null then
    raw := floor(extract(epoch from (r.clock_out - r.clock_in)) / 60)::int;
    if raw < 240 then brk := 0; end if;
  end if;
  update pos.att_records set late_min = late, early_min = early, ot_min = ot, break_min = brk,
    work_min = case when clock_out is null then null else greatest(0, raw - brk) end,
    ot_approved = case when ot = 0 then false else ot_approved end, updated_at = now()
  where id = rid;
end $$;

-- ---------- ค่าแรงของพนักงานหนึ่งคนในช่วงวัน (คำนวณจากข้อมูลจริง) ----------
create or replace function pos._att_pay(p_staff text, p_from date, p_to date, p_payroll text default null) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare pr pos.att_profiles; c jsonb := pos._att_cfg();
  v_days int; v_reg int; v_otp int; v_otw int; v_late int; v_lc int; v_abs int; v_pd int;
  v_base numeric := 0; v_eq numeric := 0; v_mult numeric; v_otpay numeric; v_lded numeric;
  v_bonus numeric; v_comm numeric; v_tip numeric; v_svc numeric; v_adv numeric; v_ded numeric; v_gross numeric; v_dd numeric;
begin
  select * into pr from pos.att_profiles where staff_id = p_staff;
  if not found then pr.pay_type := 'hourly'; pr.rate := 0; end if;
  select count(distinct work_day) filter (where work_min > 0), coalesce(sum(greatest(0, work_min - ot_min)), 0),
         coalesce(sum(case when ot_approved then ot_min else 0 end), 0), coalesce(sum(case when ot_approved then 0 else ot_min end), 0),
         coalesce(sum(late_min), 0), count(*) filter (where late_min > 0)
    into v_days, v_reg, v_otp, v_otw, v_late, v_lc
    from pos.att_records where staff_id = p_staff and clock_out is not null and work_day between p_from and p_to;
  v_pd := p_to - p_from + 1;
  if pr.pay_type = 'daily' then v_base := v_days * pr.rate; v_eq := pr.rate / 8;
  elsif pr.pay_type = 'monthly' then v_base := round(pr.rate * least(1, v_pd / 30.0), 2); v_eq := pr.rate / 30 / 8;
  else v_base := round(v_reg / 60.0 * pr.rate, 2); v_eq := pr.rate; end if;
  v_mult := coalesce(pr.ot_mult, (c ->> 'ot_mult')::numeric);
  v_otpay := round(v_otp / 60.0 * v_eq * v_mult, 2);
  v_lded := round(v_late * coalesce((c ->> 'late_deduct_per_min')::numeric, 0), 2);
  select coalesce(sum(amount) filter (where kind = 'bonus'), 0), coalesce(sum(amount) filter (where kind = 'commission'), 0),
         coalesce(sum(amount) filter (where kind = 'tip'), 0), coalesce(sum(amount) filter (where kind = 'service'), 0),
         coalesce(sum(amount) filter (where kind = 'advance'), 0), coalesce(sum(amount) filter (where kind = 'deduction'), 0)
    into v_bonus, v_comm, v_tip, v_svc, v_adv, v_ded
    from pos.att_items where staff_id = p_staff and day between p_from and p_to and (payroll_id is null or payroll_id = p_payroll);
  select count(*) into v_abs from pos.att_plans p where p.staff_id = p_staff and p.kind = 'work' and p.day between p_from and least(p_to, pos._att_today() - 1)
    and not exists (select 1 from pos.att_records r where r.staff_id = p.staff_id and r.work_day = p.day);
  v_gross := v_base + v_otpay + v_bonus + v_comm + v_tip + v_svc;
  v_dd := v_lded + v_adv + v_ded;
  return jsonb_build_object('pay_type', pr.pay_type, 'rate', pr.rate, 'days', v_days, 'reg_min', v_reg, 'ot_paid_min', v_otp, 'ot_pending_min', v_otw,
    'late_min', v_late, 'late_count', v_lc, 'absent_days', v_abs, 'period_days', v_pd, 'ot_mult', v_mult,
    'base', v_base, 'ot_pay', v_otpay, 'bonus', v_bonus, 'commission', v_comm, 'tip', v_tip, 'service', v_svc,
    'late_deduct', v_lded, 'advance', v_adv, 'deduction', v_ded, 'gross', v_gross, 'deductions', v_dd, 'net', v_gross - v_dd, 'pass_through', v_tip + v_svc);
end $$;

-- ตรวจสิทธิ์ขายฝั่ง Backend: บิลที่ขายระหว่างอยู่ในกะ (เผื่อบิลออฟไลน์ที่ส่งทีหลัง และนาฬิกาเครื่องคลาดเคลื่อน 10 นาที)
create or replace function pos._att_sale_ok(p_staff text, p_ts bigint) returns boolean
language plpgsql stable security definer set search_path = pos as $$
declare c jsonb := pos._att_cfg(); t timestamptz := to_timestamp(p_ts / 1000.0);
begin
  if not coalesce((c ->> 'enabled')::boolean, false) or not coalesce((c ->> 'enforce_sales')::boolean, true) then return true; end if;
  if p_staff is null or p_staff = '' then return true; end if;
  if not exists (select 1 from pos.staff where id = p_staff) then return true; end if;
  if exists (select 1 from pos.staff where id = p_staff and role = 'ADMIN') or exists (select 1 from pos.att_profiles where staff_id = p_staff and exempt) then return true; end if;
  return exists (select 1 from pos.att_records r where r.staff_id = p_staff and r.clock_in <= t + interval '10 minutes'
                  and (r.clock_out is null or t <= r.clock_out + interval '10 minutes'));
end $$;

-- ---------- พนักงาน: สถานะ / ลงเวลา / ข้อมูลของตัวเอง ----------
create or replace function pos.att_state(p_staff text, p_pin text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare w record; r pos.att_records; c jsonb := pos._att_cfg();
begin
  select * into w from pos._att_who(p_staff, p_pin);
  select * into r from pos.att_records where staff_id = w.sid and clock_out is null;
  return jsonb_build_object('enabled', (c ->> 'enabled')::boolean, 'exempt', w.is_exempt, 'mgr', w.is_mgr, 'name', w.sname, 'role', w.srole, 'job', w.job,
    'now', (extract(epoch from clock_timestamp()) * 1000)::bigint, 'cfg', c - 'notify', 'notify', c -> 'notify',
    'open', case when r.id is not null then to_jsonb(r) end,
    'plans', coalesce((select jsonb_agg(to_jsonb(p) order by p.day) from pos.att_plans p where p.staff_id = w.sid and p.day between pos._att_today() - 1 and pos._att_today() + 1), '[]'::jsonb));
end $$;

create or replace function pos.att_clock(p_staff text, p_pin text, p_action text, p_lat float8, p_lng float8, p_acc float8, p_age_ms float8, p_device text default '') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare w record; c jsonb := pos._att_cfg(); r pos.att_records; pl pos.att_plans; dist float8; rid text; v_msg text; v_in timestamptz;
begin
  select * into w from pos._att_who(p_staff, p_pin);
  if p_action not in ('in', 'out') then raise exception 'คำสั่งไม่ถูกต้อง'; end if;
  if not coalesce((c ->> 'enabled')::boolean, false) then raise exception 'ระบบลงเวลาปิดใช้งานอยู่'; end if;
  if w.is_exempt then raise exception 'บัญชีนี้ไม่ต้องลงเวลา'; end if;
  if (c ->> 'lat') is null or (c ->> 'lng') is null then raise exception 'ร้านยังไม่ได้ตั้งพิกัด — แจ้งผู้จัดการให้ตั้งค่าที่หลังบ้าน'; end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'ไม่พบตำแหน่ง GPS'; end if;
  if p_acc is null or p_acc > (c ->> 'max_acc')::float8 then raise exception 'GPS ไม่แม่นยำพอ (คลาดเคลื่อน ±% ม.) กรุณาตรวจสอบตำแหน่งใหม่', round(coalesce(p_acc, 0)); end if;
  if p_age_ms is null or p_age_ms > (c ->> 'max_age_s')::float8 * 1000 then raise exception 'ข้อมูล GPS เก่าเกินไป กรุณาตรวจสอบตำแหน่งใหม่'; end if;
  dist := pos._att_dist(p_lat, p_lng, (c ->> 'lat')::float8, (c ->> 'lng')::float8);
  if dist > (c ->> 'radius')::float8 then raise exception 'อยู่นอกพื้นที่ร้าน (ห่างประมาณ % ม. · อนุญาต % ม.)', round(dist), (c ->> 'radius')::int; end if;
  perform pg_advisory_xact_lock(hashtext('att:' || w.sid));
  select * into r from pos.att_records where staff_id = w.sid and clock_out is null;
  if p_action = 'in' then
    if found then return jsonb_build_object('ok', true, 'already', true, 'record', to_jsonb(r), 'now', (extract(epoch from clock_timestamp()) * 1000)::bigint); end if;
    pl := pos._att_match_plan(w.sid, now());
    rid := pos._att_id();
    insert into pos.att_records (id, staff_id, work_day, clock_in, in_lat, in_lng, in_dist, in_acc, device, plan_id, created_by)
    values (rid, w.sid, coalesce(pl.day, pos._att_today()), now(), p_lat, p_lng, round(dist::numeric, 1), round(p_acc::numeric, 1), left(coalesce(p_device, ''), 60), pl.id, w.sid);
    perform pos._att_calc(rid);
    select * into r from pos.att_records where id = rid;
    v_msg := '🟢 <b>เข้างาน</b> ' || pos._att_esc(w.sname) || case when w.job <> '' then ' (' || pos._att_esc(w.job) || ')' else '' end
      || E'\n🕒 ' || pos._att_hhmm(r.clock_in) || ' · ห่างร้าน ' || round(dist) || ' ม.';
    perform pos._att_tg('in', v_msg);
    if r.late_min > 0 then perform pos._att_tg('late', '⏰ <b>มาสาย</b> ' || pos._att_esc(w.sname) || ' · สาย ' || r.late_min || ' นาที'); end if;
  else
    if not found then raise exception 'ยังไม่ได้ลงเวลาเข้างาน'; end if;
    update pos.att_records set clock_out = now(), out_lat = p_lat, out_lng = p_lng, out_dist = round(dist::numeric, 1), out_acc = round(p_acc::numeric, 1), updated_at = now() where id = r.id;
    perform pos._att_calc(r.id);
    if coalesce((c ->> 'auto_ot')::boolean, false) then update pos.att_records set ot_approved = ot_min > 0 where id = r.id; end if;
    select * into r from pos.att_records where id = r.id;
    v_msg := '🔴 <b>ออกงาน</b> ' || pos._att_esc(w.sname) || E'\n🕒 ' || pos._att_hhmm(r.clock_in) || ' – ' || pos._att_hhmm(r.clock_out)
      || ' · ทำงาน ' || (r.work_min / 60) || ' ชม. ' || (r.work_min % 60) || ' น.' || case when r.ot_min > 0 then ' · OT ' || r.ot_min || ' น.' else '' end;
    perform pos._att_tg('out', v_msg);
  end if;
  return jsonb_build_object('ok', true, 'record', to_jsonb(r), 'dist', round(dist), 'now', (extract(epoch from clock_timestamp()) * 1000)::bigint);
end $$;

create or replace function pos.att_my(p_staff text, p_pin text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare w record;
begin
  select * into w from pos._att_who(p_staff, p_pin);
  return jsonb_build_object('now', (extract(epoch from clock_timestamp()) * 1000)::bigint,
    'records', coalesce((select jsonb_agg(to_jsonb(r) order by r.clock_in desc) from pos.att_records r where r.staff_id = w.sid and r.work_day between p_from and p_to), '[]'::jsonb),
    'plans', coalesce((select jsonb_agg(to_jsonb(p) order by p.day) from pos.att_plans p where p.staff_id = w.sid and p.day between p_from and p_to + 14), '[]'::jsonb),
    'requests', coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc) from (select * from pos.att_requests where staff_id = w.sid order by created_at desc limit 50) q), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(to_jsonb(i) order by i.day desc) from pos.att_items i where i.staff_id = w.sid and i.day between p_from and p_to), '[]'::jsonb),
    'payrolls', coalesce((select jsonb_agg(jsonb_build_object('id', y.id, 'from_day', y.from_day, 'to_day', y.to_day, 'net', y.net, 'status', y.status, 'paid_at', y.paid_at) order by y.from_day desc)
                           from pos.att_payroll y where y.staff_id = w.sid and y.status in ('approved', 'paid')), '[]'::jsonb),
    'est', pos._att_pay(w.sid, p_from, p_to), 'job', w.job);
end $$;

create or replace function pos.att_req_create(p_staff text, p_pin text, p_kind text, p_day date, p_payload jsonb, p_reason text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare w record; rid text := pos._att_id(); pay jsonb := coalesce(p_payload, '{}'::jsonb); label text;
begin
  select * into w from pos._att_who(p_staff, p_pin);
  if p_kind not in ('fix_time', 'forgot', 'leave', 'ot') then raise exception 'ประเภทคำขอไม่ถูกต้อง'; end if;
  perform pos._att_need_reason(p_reason);
  if p_kind = 'fix_time' and not exists (select 1 from pos.att_records where id = pay ->> 'record_id' and staff_id = w.sid) then raise exception 'ไม่พบรายการลงเวลาที่ต้องการแก้'; end if;
  if p_kind = 'ot' and not exists (select 1 from pos.att_records where id = pay ->> 'record_id' and staff_id = w.sid and ot_min > 0) then raise exception 'รายการนี้ไม่มี OT'; end if;
  if p_kind in ('fix_time', 'forgot') then
    if p_kind = 'forgot' and ((pay ->> 'in') is null or (pay ->> 'out') is null) then raise exception 'ระบุเวลาเข้าและออกงาน'; end if;
    if p_kind = 'forgot' and (pay ->> 'out')::timestamp <= (pay ->> 'in')::timestamp then raise exception 'เวลาออกต้องหลังเวลาเข้า'; end if;
  end if;
  if p_kind = 'leave' and ((pay ->> 'from') is null or (pay ->> 'to') is null or (pay ->> 'to')::date < (pay ->> 'from')::date or (pay ->> 'to')::date - (pay ->> 'from')::date > 60) then raise exception 'ช่วงวันลาไม่ถูกต้อง'; end if;
  insert into pos.att_requests (id, staff_id, kind, work_day, payload, reason) values (rid, w.sid, p_kind, p_day, pay, btrim(p_reason));
  label := case p_kind when 'fix_time' then 'ขอแก้ไขเวลา' when 'forgot' then 'แจ้งลืมลงเวลา' when 'leave' then 'ขอลางาน' else 'ขอ OT' end;
  perform pos._att_tg('request', '📝 <b>' || label || '</b> ' || pos._att_esc(w.sname) || E'\nเหตุผล: ' || pos._att_esc(btrim(p_reason)));
  return jsonb_build_object('ok', true, 'id', rid);
end $$;

-- ---------- ผู้จัดการ: ภาพรวม ----------
create or replace function pos.att_admin_overview(p_actor text, p_pin text, p_day date) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; c jsonb := pos._att_cfg(); s record; pl pos.att_plans; r pos.att_records; w record; st text; rows jsonb := '[]'::jsonb; est jsonb;
  today date := pos._att_today(); absent_after interval; tot int := 0; n_in int := 0; n_work int := 0; n_not int := 0; n_late int := 0; n_abs int := 0; n_out int := 0; n_off int := 0;
  mins bigint := 0; wage numeric := 0; wm int;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  absent_after := make_interval(mins => (c ->> 'absent_after_min')::int);
  for s in select st0.id, st0.name, st0.role, coalesce(p.job, '') as job, coalesce(p.pay_type, 'hourly') as pay_type, coalesce(p.rate, 0) as rate, coalesce(p.is_manager, false) as is_manager
             from pos.staff st0 left join pos.att_profiles p on p.staff_id = st0.id
            where st0.active and st0.role <> 'ADMIN' and not coalesce(p.exempt, false) order by st0.name loop
    tot := tot + 1;
    pl := null; r := null;
    select * into pl from pos.att_plans where staff_id = s.id and day = p_day;
    if p_day = today then select * into r from pos.att_records where staff_id = s.id and clock_out is null; end if;
    if r.id is null then select * into r from pos.att_records where staff_id = s.id and work_day = p_day order by clock_in desc limit 1; end if;
    if r.id is not null then
      n_in := n_in + 1;
      if r.clock_out is null then st := 'working'; n_work := n_work + 1; wm := floor(extract(epoch from (now() - r.clock_in)) / 60)::int;
      else st := 'out'; n_out := n_out + 1; wm := coalesce(r.work_min, 0); end if;
      mins := mins + wm;
      if r.late_min > 0 then n_late := n_late + 1; end if;
    else
      wm := 0;
      if pl.id is not null and pl.kind = 'leave' then st := 'leave'; n_off := n_off + 1;
      elsif pl.id is not null and pl.kind in ('off', 'holiday') then st := 'off'; n_off := n_off + 1;
      elsif pl.id is not null and pl.kind = 'work' and (p_day < today or (p_day = today and pl.start_t is not null and now() > (select x.s from pos._att_win(pl) x) + absent_after)) then st := 'absent'; n_abs := n_abs + 1;
      else st := 'not_in'; n_not := n_not + 1; end if;
    end if;
    est := case when r.id is not null and r.clock_out is not null then pos._att_pay(s.id, r.work_day, r.work_day) else null end;
    if est is not null then wage := wage + (est ->> 'gross')::numeric - (est ->> 'pass_through')::numeric; end if;
    rows := rows || jsonb_build_array(jsonb_build_object('id', s.id, 'name', s.name, 'role', s.role, 'job', s.job, 'pay_type', s.pay_type, 'rate', s.rate, 'is_manager', s.is_manager,
      'state', st, 'plan', case when pl.id is not null then to_jsonb(pl) end, 'rec', case when r.id is not null then to_jsonb(r) end, 'work_min', wm,
      'wage', case when est is not null then (est ->> 'base')::numeric + (est ->> 'ot_pay')::numeric end));
  end loop;
  return jsonb_build_object('day', p_day, 'now', (extract(epoch from clock_timestamp()) * 1000)::bigint, 'rows', rows,
    'counts', jsonb_build_object('total', tot, 'in', n_in, 'working', n_work, 'not_in', n_not, 'late', n_late, 'absent', n_abs, 'out', n_out, 'off', n_off, 'work_min', mins, 'wage', wage),
    'pending_requests', (select count(*) from pos.att_requests where status = 'pending'),
    'cfg', c);
end $$;

create or replace function pos.att_admin_records(p_actor text, p_pin text, p_from date, p_to date, p_staff text default null) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  return coalesce((select jsonb_agg(to_jsonb(r) || jsonb_build_object('name', s.name) order by r.clock_in desc)
    from pos.att_records r join pos.staff s on s.id = r.staff_id
    where r.work_day between p_from and p_to and (p_staff is null or r.staff_id = p_staff)), '[]'::jsonb);
end $$;

create or replace function pos.att_admin_staff(p_actor text, p_pin text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  return jsonb_build_object('cfg', pos._att_cfg(), 'staff', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'role', s.role, 'job', coalesce(p.job, ''), 'pay_type', coalesce(p.pay_type, 'hourly'),
    'rate', coalesce(p.rate, 0), 'ot_mult', p.ot_mult, 'break_min', coalesce(p.break_min, 0), 'is_manager', coalesce(p.is_manager, false), 'exempt', coalesce(p.exempt, false)) order by s.name)
    from pos.staff s left join pos.att_profiles p on p.staff_id = s.id where s.active), '[]'::jsonb));
end $$;

create or replace function pos.att_admin_profile_save(p_actor text, p_pin text, p_staff text, p_profile jsonb, p_reason text default '') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; old pos.att_profiles; pf jsonb := coalesce(p_profile, '{}'::jsonb); s pos.staff;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  select * into s from pos.staff where id = p_staff and active; if not found then raise exception 'ไม่พบพนักงาน'; end if;
  select * into old from pos.att_profiles where staff_id = p_staff;
  if (coalesce((pf ->> 'is_manager')::boolean, false) is distinct from coalesce(old.is_manager, false)) and not exists (select 1 from pos.staff where id = m.sid and role = 'ADMIN') then
    raise exception 'เฉพาะเจ้าของร้านเท่านั้นที่ตั้งสิทธิ์ผู้จัดการได้'; end if;
  if (pf ->> 'pay_type') not in ('daily', 'hourly', 'monthly') then raise exception 'ประเภทค่าแรงไม่ถูกต้อง'; end if;
  if coalesce((pf ->> 'rate')::numeric, 0) < 0 then raise exception 'อัตราค่าแรงต้องไม่ติดลบ'; end if;
  insert into pos.att_profiles (staff_id, job, pay_type, rate, ot_mult, break_min, is_manager, exempt, updated_at)
  values (p_staff, left(coalesce(pf ->> 'job', ''), 40), pf ->> 'pay_type', coalesce((pf ->> 'rate')::numeric, 0), nullif(pf ->> 'ot_mult', '')::numeric,
          coalesce((pf ->> 'break_min')::int, 0), coalesce((pf ->> 'is_manager')::boolean, false), coalesce((pf ->> 'exempt')::boolean, false), now())
  on conflict (staff_id) do update set job = excluded.job, pay_type = excluded.pay_type, rate = excluded.rate, ot_mult = excluded.ot_mult, break_min = excluded.break_min,
    is_manager = excluded.is_manager, exempt = excluded.exempt, updated_at = now();
  perform pos._att_audit(m.sid, m.sname, 'profile_save', p_staff, p_reason, jsonb_build_object('before', to_jsonb(old), 'after', pf));
  return jsonb_build_object('ok', true);
end $$;

create or replace function pos.att_admin_config_save(p_actor text, p_pin text, p_cfg jsonb, p_reason text default '') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; cur jsonb; nx jsonb := coalesce(p_cfg, '{}'::jsonb);
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  if not exists (select 1 from pos.staff where id = m.sid and role = 'ADMIN') then raise exception 'เฉพาะเจ้าของร้านเท่านั้น'; end if;
  if nx ? 'lat' and nx ->> 'lat' is not null and ((nx ->> 'lat')::float8 not between -90 and 90 or (nx ->> 'lng')::float8 not between -180 and 180) then raise exception 'พิกัดไม่ถูกต้อง'; end if;
  if nx ? 'radius' and ((nx ->> 'radius')::numeric < 10 or (nx ->> 'radius')::numeric > 2000) then raise exception 'รัศมีต้อง 10–2000 เมตร'; end if;
  if coalesce((nx ->> 'enabled')::boolean, false) and ((pos._att_cfg() || nx) ->> 'lat' is null or (pos._att_cfg() || nx) ->> 'lng' is null) then raise exception 'ตั้งพิกัดร้านก่อนเปิดระบบลงเวลา'; end if;
  select cfg into cur from pos.att_config where id = 1;
  update pos.att_config set cfg = coalesce(cur, '{}'::jsonb) || nx || case when nx ? 'notify' then jsonb_build_object('notify', coalesce(cur -> 'notify', '{}'::jsonb) || (nx -> 'notify')) else '{}'::jsonb end, updated_at = now() where id = 1;
  perform pos._att_audit(m.sid, m.sname, 'config_save', 'config', p_reason, jsonb_build_object('before', cur, 'after', nx));
  return pos._att_cfg();
end $$;

-- ---------- ตารางงาน ----------
create or replace function pos.att_admin_plans(p_actor text, p_pin text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  return coalesce((select jsonb_agg(to_jsonb(p) order by p.day, p.start_t) from pos.att_plans p where p.day between p_from and p_to), '[]'::jsonb);
end $$;
create or replace function pos.att_admin_plan_save(p_actor text, p_pin text, p_rows jsonb) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; x jsonb; n int := 0; k text;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  for x in select * from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) loop
    if coalesce((x ->> 'delete')::boolean, false) then
      delete from pos.att_plans where staff_id = x ->> 'staff_id' and day = (x ->> 'day')::date;
    else
      k := coalesce(x ->> 'kind', 'work');
      if k not in ('work', 'off', 'leave', 'holiday') then raise exception 'ประเภทกะไม่ถูกต้อง'; end if;
      if k = 'work' and ((x ->> 'start') is null or (x ->> 'end') is null or (x ->> 'start') = (x ->> 'end')) then raise exception 'กะทำงานต้องมีเวลาเข้า-ออกที่ไม่ซ้ำกัน'; end if;
      insert into pos.att_plans (id, staff_id, day, kind, start_t, end_t, job, break_min, note, created_by)
      values (pos._att_id(), x ->> 'staff_id', (x ->> 'day')::date, k, case when k = 'work' then (x ->> 'start')::time end, case when k = 'work' then (x ->> 'end')::time end,
              left(coalesce(x ->> 'job', ''), 40), nullif(x ->> 'break_min', '')::int, left(coalesce(x ->> 'note', ''), 100), m.sid)
      on conflict (staff_id, day) do update set kind = excluded.kind, start_t = excluded.start_t, end_t = excluded.end_t, job = excluded.job, break_min = excluded.break_min, note = excluded.note, created_by = m.sid;
    end if;
    n := n + 1;
  end loop;
  perform pos._att_audit(m.sid, m.sname, 'plan_save', null, 'จัดตารางงาน ' || n || ' รายการ', null);
  return jsonb_build_object('ok', true, 'n', n);
end $$;

-- ---------- แก้ไข / ลงย้อนหลัง / ปิดกะ / อนุมัติ OT (ต้องมีเหตุผล + Audit Log) ----------
create or replace function pos._att_apply_record(p_actor text, p_actor_name text, p_rec jsonb, p_reason text) returns text
language plpgsql security definer set search_path = pos as $$
declare r pos.att_records; before jsonb; v_in timestamptz; v_out timestamptz; rid text := p_rec ->> 'id'; pl pos.att_plans; sid text := p_rec ->> 'staff_id'; isnew boolean := false;
begin
  if rid is not null then
    select * into r from pos.att_records where id = rid; if not found then raise exception 'ไม่พบรายการ'; end if;
    before := to_jsonb(r); sid := r.staff_id; v_in := r.clock_in; v_out := r.clock_out;
  else
    isnew := true; rid := pos._att_id();
    if not exists (select 1 from pos.staff where id = sid) then raise exception 'ไม่พบพนักงาน'; end if;
  end if;
  if p_rec ? 'in' and p_rec ->> 'in' is not null then v_in := ((p_rec ->> 'in')::timestamp at time zone 'Asia/Bangkok'); end if;
  if p_rec ? 'out' then v_out := case when p_rec ->> 'out' is null then null else ((p_rec ->> 'out')::timestamp at time zone 'Asia/Bangkok') end; end if;
  if coalesce((p_rec ->> 'close_now')::boolean, false) then v_out := now(); end if;
  if v_in is null then raise exception 'ต้องระบุเวลาเข้างาน'; end if;
  if v_out is not null and v_out <= v_in then raise exception 'เวลาออกต้องหลังเวลาเข้า'; end if;
  if v_in > now() + interval '5 minutes' or v_out > now() + interval '5 minutes' then raise exception 'ห้ามลงเวลาล่วงหน้า'; end if;
  if exists (select 1 from pos.att_records o where o.staff_id = sid and o.id <> rid
               and tstzrange(o.clock_in, coalesce(o.clock_out, 'infinity'), '[)') && tstzrange(v_in, coalesce(v_out, 'infinity'), '[)')) then
    raise exception 'ช่วงเวลานี้ซ้อนกับรายการลงเวลาอื่นของพนักงาน'; end if;
  pl := pos._att_match_plan(sid, v_in);
  if isnew then
    insert into pos.att_records (id, staff_id, work_day, clock_in, clock_out, plan_id, note, manual, edited, created_by)
    values (rid, sid, coalesce(pl.day, (v_in at time zone 'Asia/Bangkok')::date), v_in, v_out, pl.id, left(coalesce(p_rec ->> 'note', ''), 200), true, true, p_actor);
  else
    update pos.att_records set clock_in = v_in, clock_out = v_out, plan_id = pl.id, work_day = coalesce(pl.day, (v_in at time zone 'Asia/Bangkok')::date),
      note = case when p_rec ? 'note' then left(coalesce(p_rec ->> 'note', ''), 200) else note end, edited = true, updated_at = now() where id = rid;
  end if;
  perform pos._att_calc(rid);
  if p_rec ? 'ot_approved' then update pos.att_records set ot_approved = coalesce((p_rec ->> 'ot_approved')::boolean, false) and ot_min > 0 where id = rid; end if;
  perform pos._att_audit(p_actor, p_actor_name, case when isnew then 'record_add' else 'record_edit' end, rid, p_reason,
    jsonb_build_object('staff_id', sid, 'before', before, 'after', (select to_jsonb(x) from pos.att_records x where x.id = rid)));
  return rid;
end $$;

create or replace function pos.att_admin_record_save(p_actor text, p_pin text, p_rec jsonb, p_reason text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; rid text; r pos.att_records;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  perform pos._att_need_reason(p_reason);
  if coalesce((p_rec ->> 'delete')::boolean, false) then
    select * into r from pos.att_records where id = p_rec ->> 'id'; if not found then raise exception 'ไม่พบรายการ'; end if;
    delete from pos.att_records where id = r.id;
    perform pos._att_audit(m.sid, m.sname, 'record_delete', r.id, p_reason, jsonb_build_object('before', to_jsonb(r)));
    return jsonb_build_object('ok', true, 'deleted', true);
  end if;
  rid := pos._att_apply_record(m.sid, m.sname, p_rec, btrim(p_reason));
  return jsonb_build_object('ok', true, 'id', rid, 'record', (select to_jsonb(x) from pos.att_records x where x.id = rid));
end $$;

create or replace function pos.att_admin_ot(p_actor text, p_pin text, p_id text, p_approve boolean, p_reason text default '') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  update pos.att_records set ot_approved = (p_approve and ot_min > 0), updated_at = now() where id = p_id;
  if not found then raise exception 'ไม่พบรายการ'; end if;
  perform pos._att_audit(m.sid, m.sname, case when p_approve then 'ot_approve' else 'ot_reject' end, p_id, p_reason, null);
  return jsonb_build_object('ok', true);
end $$;

-- ---------- คำขอ (ลืมลงเวลา / แก้เวลา / ลา / OT) ----------
create or replace function pos.att_admin_requests(p_actor text, p_pin text, p_status text default 'pending') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  return coalesce((select jsonb_agg(to_jsonb(q) || jsonb_build_object('name', s.name,
      'rec', (select to_jsonb(r) from pos.att_records r where r.id = q.payload ->> 'record_id')) order by q.created_at desc)
    from (select * from pos.att_requests where (p_status is null or status = p_status) order by created_at desc limit 100) q join pos.staff s on s.id = q.staff_id), '[]'::jsonb);
end $$;
create or replace function pos.att_admin_decide(p_actor text, p_pin text, p_id text, p_approve boolean, p_note text default '') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; q pos.att_requests; pay jsonb; d date; rid text;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  select * into q from pos.att_requests where id = p_id for update;
  if not found then raise exception 'ไม่พบคำขอ'; end if;
  if q.status <> 'pending' then raise exception 'คำขอนี้ถูกดำเนินการไปแล้ว'; end if;
  if not p_approve then perform pos._att_need_reason(p_note); end if;
  pay := q.payload;
  if p_approve then
    if q.kind = 'fix_time' then
      rid := pos._att_apply_record(m.sid, m.sname, jsonb_build_object('id', pay ->> 'record_id', 'in', pay ->> 'in', 'out', pay -> 'out') - case when pay ? 'in' then '' else 'in' end - case when pay ? 'out' then '' else 'out' end,
        'อนุมัติคำขอแก้ไขเวลา: ' || q.reason);
    elsif q.kind = 'forgot' then
      rid := pos._att_apply_record(m.sid, m.sname, jsonb_build_object('staff_id', q.staff_id, 'in', pay ->> 'in', 'out', pay ->> 'out', 'note', 'แจ้งลืมลงเวลา: ' || q.reason), 'อนุมัติคำขอแจ้งลืมลงเวลา');
    elsif q.kind = 'leave' then
      for d in select generate_series((pay ->> 'from')::date, (pay ->> 'to')::date, interval '1 day')::date loop
        insert into pos.att_plans (id, staff_id, day, kind, note, created_by) values (pos._att_id(), q.staff_id, d, 'leave', left(coalesce(pay ->> 'type', 'ลางาน'), 100), m.sid)
        on conflict (staff_id, day) do update set kind = 'leave', start_t = null, end_t = null, note = excluded.note, created_by = m.sid;
      end loop;
    elsif q.kind = 'ot' then
      update pos.att_records set ot_approved = ot_min > 0, updated_at = now() where id = pay ->> 'record_id';
    end if;
  end if;
  update pos.att_requests set status = case when p_approve then 'approved' else 'rejected' end, decided_by = m.sid, decided_at = now(), decide_note = left(coalesce(p_note, ''), 200) where id = p_id;
  perform pos._att_audit(m.sid, m.sname, case when p_approve then 'request_approve' else 'request_reject' end, p_id, coalesce(nullif(p_note, ''), q.reason), to_jsonb(q));
  return jsonb_build_object('ok', true);
end $$;

-- ---------- รายการค่าแรงเพิ่ม/หัก (โบนัส คอมมิชชัน เบิกล่วงหน้า ทิป Service) ----------
create or replace function pos.att_admin_items(p_actor text, p_pin text, p_from date, p_to date, p_staff text default null) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  return coalesce((select jsonb_agg(to_jsonb(i) || jsonb_build_object('name', s.name) order by i.day desc, i.created_at desc)
    from pos.att_items i join pos.staff s on s.id = i.staff_id where i.day between p_from and p_to and (p_staff is null or i.staff_id = p_staff)), '[]'::jsonb);
end $$;
create or replace function pos.att_admin_item_save(p_actor text, p_pin text, p_staff text, p_day date, p_kind text, p_amount numeric, p_note text default '') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; iid text := pos._att_id(); eid text; sname text;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  if p_kind not in ('bonus', 'commission', 'advance', 'tip', 'service', 'deduction') then raise exception 'ประเภทรายการไม่ถูกต้อง'; end if;
  if coalesce(p_amount, 0) <= 0 then raise exception 'จำนวนเงินต้องมากกว่า 0'; end if;
  select name into sname from pos.staff where id = p_staff; if not found then raise exception 'ไม่พบพนักงาน'; end if;
  if p_kind = 'advance' then  -- เงินเบิกล่วงหน้า = เงินออกจากร้านจริง บันทึกเป็นรายจ่ายทันที (ตอนจ่ายค่าแรงจะถูกหักออกจากยอดจ่าย จึงไม่นับซ้ำ)
    eid := 'adv:' || iid;
    insert into pos.expenses (id, day, category, amount, note, by_name) values (eid, p_day, 'เงินเดือน/ค่าแรง', p_amount, 'เบิกล่วงหน้า ' || sname || case when coalesce(p_note, '') <> '' then ' · ' || p_note else '' end, m.sname);
  end if;
  insert into pos.att_items (id, staff_id, day, kind, amount, note, created_by, expense_id) values (iid, p_staff, p_day, p_kind, p_amount, left(coalesce(p_note, ''), 100), m.sid, eid);
  perform pos._att_audit(m.sid, m.sname, 'item_add', iid, p_kind || ' ' || p_amount, jsonb_build_object('staff_id', p_staff, 'day', p_day));
  return jsonb_build_object('ok', true, 'id', iid);
end $$;
create or replace function pos.att_admin_item_delete(p_actor text, p_pin text, p_id text, p_reason text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; i pos.att_items;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  perform pos._att_need_reason(p_reason);
  select * into i from pos.att_items where id = p_id; if not found then raise exception 'ไม่พบรายการ'; end if;
  if i.payroll_id is not null then raise exception 'รายการนี้ถูกรวมในค่าแรงที่อนุมัติแล้ว ลบไม่ได้'; end if;
  if i.expense_id is not null then delete from pos.expenses where id = i.expense_id; end if;
  delete from pos.att_items where id = p_id;
  perform pos._att_audit(m.sid, m.sname, 'item_delete', p_id, p_reason, to_jsonb(i));
  return jsonb_build_object('ok', true);
end $$;

-- ---------- ค่าแรง: คำนวณ → บันทึกร่าง → อนุมัติ → จ่าย (เชื่อมรายจ่ายเดิม ไม่ซ้ำ) ----------
create or replace function pos.att_payroll_calc(p_actor text, p_pin text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; s record; out jsonb := '[]'::jsonb; d jsonb; ex pos.att_payroll;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  if p_to < p_from or p_to - p_from > 92 then raise exception 'ช่วงวันที่ไม่ถูกต้อง (ไม่เกิน 93 วัน)'; end if;
  for s in select st.id, st.name, st.role, coalesce(p.job, '') as job from pos.staff st left join pos.att_profiles p on p.staff_id = st.id
            where st.active and (p.staff_id is not null or exists (select 1 from pos.att_records r where r.staff_id = st.id and r.work_day between p_from and p_to)) order by st.name loop
    ex := null;
    select * into ex from pos.att_payroll where staff_id = s.id and from_day = p_from and to_day = p_to;
    d := pos._att_pay(s.id, p_from, p_to, ex.id);
    out := out || jsonb_build_array(d || jsonb_build_object('staff_id', s.id, 'name', s.name, 'job', s.job, 'payroll_id', ex.id, 'status', ex.status,
      'overlap', exists (select 1 from pos.att_payroll o where o.staff_id = s.id and o.status in ('approved', 'paid') and o.from_day <= p_to and o.to_day >= p_from and o.id is distinct from ex.id)));
  end loop;
  return out;
end $$;
create or replace function pos.att_payroll_save(p_actor text, p_pin text, p_from date, p_to date, p_staff text[]) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; sid text; d jsonb; ex pos.att_payroll; n int := 0; skipped jsonb := '[]'::jsonb;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  foreach sid in array coalesce(p_staff, '{}') loop
    select * into ex from pos.att_payroll where staff_id = sid and from_day = p_from and to_day = p_to;
    if found and ex.status <> 'draft' then skipped := skipped || to_jsonb(sid); continue; end if;
    if exists (select 1 from pos.att_payroll o where o.staff_id = sid and o.status in ('approved', 'paid') and o.from_day <= p_to and o.to_day >= p_from) then skipped := skipped || to_jsonb(sid); continue; end if;
    d := pos._att_pay(sid, p_from, p_to, ex.id);
    insert into pos.att_payroll (id, staff_id, from_day, to_day, detail, gross, deductions, net, pass_through, created_by)
    values (pos._att_id(), sid, p_from, p_to, d, (d ->> 'gross')::numeric, (d ->> 'deductions')::numeric, (d ->> 'net')::numeric, (d ->> 'pass_through')::numeric, m.sid)
    on conflict (staff_id, from_day, to_day) do update set detail = excluded.detail, gross = excluded.gross, deductions = excluded.deductions, net = excluded.net, pass_through = excluded.pass_through
      where pos.att_payroll.status = 'draft';
    n := n + 1;
  end loop;
  perform pos._att_audit(m.sid, m.sname, 'payroll_draft', null, p_from || ' ถึง ' || p_to, jsonb_build_object('n', n, 'skipped', skipped));
  return jsonb_build_object('ok', true, 'saved', n, 'skipped', skipped);
end $$;
create or replace function pos.att_payroll_list(p_actor text, p_pin text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  return coalesce((select jsonb_agg(to_jsonb(y) || jsonb_build_object('name', s.name) order by y.from_day desc, s.name)
    from pos.att_payroll y join pos.staff s on s.id = y.staff_id where y.from_day <= p_to and y.to_day >= p_from), '[]'::jsonb);
end $$;
create or replace function pos.att_payroll_set(p_actor text, p_pin text, p_id text, p_action text, p_reason text default '') returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; y pos.att_payroll; eid text; amt numeric; sname text;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  select * into y from pos.att_payroll where id = p_id for update;
  if not found then raise exception 'ไม่พบรายการค่าแรง'; end if;
  select name into sname from pos.staff where id = y.staff_id;
  if p_action = 'approve' then
    if y.status <> 'draft' then raise exception 'อนุมัติได้เฉพาะรายการร่าง'; end if;
    -- คำนวณใหม่ ณ ตอนอนุมัติ แล้วล็อกรายการเพิ่ม/หักเข้ากับงวดนี้
    update pos.att_payroll set detail = pos._att_pay(y.staff_id, y.from_day, y.to_day, y.id) where id = y.id;
    update pos.att_payroll set gross = (detail ->> 'gross')::numeric, deductions = (detail ->> 'deductions')::numeric, net = (detail ->> 'net')::numeric,
      pass_through = (detail ->> 'pass_through')::numeric, status = 'approved', approved_by = m.sid, approved_at = now() where id = y.id;
    update pos.att_items set payroll_id = y.id where staff_id = y.staff_id and day between y.from_day and y.to_day and payroll_id is null;
  elsif p_action = 'pay' then
    if y.status <> 'approved' then raise exception 'ต้องอนุมัติก่อนจึงจะจ่ายได้'; end if;
    eid := 'pay:' || y.id; amt := greatest(0, y.net - y.pass_through);
    if amt > 0 then
      insert into pos.expenses (id, day, category, amount, note, by_name)
      values (eid, pos._att_today(), 'เงินเดือน/ค่าแรง', amt, 'ค่าแรง ' || sname || ' ' || y.from_day || ' ถึง ' || y.to_day, m.sname) on conflict (id) do nothing;
    end if;
    update pos.att_payroll set status = 'paid', paid_by = m.sid, paid_at = now(), expense_id = case when amt > 0 then eid end where id = y.id;
  elsif p_action = 'delete' then
    if y.status <> 'draft' then raise exception 'ลบได้เฉพาะรายการร่าง'; end if;
    delete from pos.att_payroll where id = y.id;
  elsif p_action = 'unapprove' then
    if y.status <> 'approved' then raise exception 'ยกเลิกอนุมัติได้เฉพาะที่ยังไม่จ่าย'; end if;
    perform pos._att_need_reason(p_reason);
    update pos.att_items set payroll_id = null where payroll_id = y.id;
    update pos.att_payroll set status = 'draft', approved_by = null, approved_at = null where id = y.id;
  else raise exception 'คำสั่งไม่ถูกต้อง'; end if;
  perform pos._att_audit(m.sid, m.sname, 'payroll_' || p_action, p_id, p_reason, jsonb_build_object('staff_id', y.staff_id, 'net', y.net));
  return jsonb_build_object('ok', true);
end $$;

create or replace function pos.att_admin_audit(p_actor text, p_pin text, p_limit int default 100) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record;
begin
  select * into m from pos._att_mgr(p_actor, p_pin);
  return coalesce((select jsonb_agg(to_jsonb(a) order by a.id desc) from (select * from pos.att_audit order by id desc limit least(greatest(p_limit, 1), 500)) a), '[]'::jsonb);
end $$;

-- ---------- ตรวจและแจ้งเตือนเอง: ลืมลงเวลาออก / ขาดงาน / สรุปประจำวัน (เรียกจากเครื่องใดก็ได้ที่เปิด POS อยู่ ไม่คืนข้อมูลใคร ไม่ต้องใช้ cron) ----------
create or replace function pos.att_sweep(p_actor text, p_pin text) returns jsonb
language plpgsql security definer set search_path = pos as $$
declare m record; c jsonb := pos._att_cfg(); r record; p pos.att_plans; w record; sent int := 0; today date := pos._att_today(); y date := pos._att_today() - 1;
  n_in int; n_late int; n_abs int; mins bigint; wage numeric; tot int; est jsonb; lines text := ''; sname text; rr pos.att_records; v_end timestamptz;
begin
  select * into m from pos._att_who(p_actor, p_pin);
  if not coalesce((c ->> 'enabled')::boolean, false) then return jsonb_build_object('ok', true, 'sent', 0); end if;
  for rr in select * from pos.att_records where clock_out is null loop
    select name into sname from pos.staff where id = rr.staff_id;
    v_end := null;
    if rr.plan_id is not null then select * into p from pos.att_plans where id = rr.plan_id; if found then select * into w from pos._att_win(p); v_end := w.e; end if; end if;
    if (v_end is not null and now() > v_end + make_interval(mins => (c ->> 'forgot_after_min')::int))
       or (v_end is null and now() - rr.clock_in > make_interval(hours => (c ->> 'max_shift_h')::int)) then
      insert into pos.att_notified (key) values ('forgot:' || rr.id) on conflict do nothing;
      if found then perform pos._att_tg('forgot', '⚠️ <b>ลืมลงเวลาออก?</b> ' || pos._att_esc(sname) || E'\nเข้างาน ' || pos._att_hhmm(rr.clock_in) || ' · ยังไม่ออกงาน'); sent := sent + 1; end if;
    end if;
  end loop;
  for p in select * from pos.att_plans where kind = 'work' and day between y and today and start_t is not null and end_t is not null loop
    select * into w from pos._att_win(p);
    if now() > w.s + make_interval(mins => (c ->> 'absent_after_min')::int)
       and not exists (select 1 from pos.att_records ar where ar.staff_id = p.staff_id and (ar.work_day = p.day or ar.plan_id = p.id))
       and exists (select 1 from pos.staff s where s.id = p.staff_id and s.active) then
      insert into pos.att_notified (key) values ('absent:' || p.id) on conflict do nothing;
      if found then
        select name into sname from pos.staff where id = p.staff_id;
        perform pos._att_tg('absent', '🚫 <b>ยังไม่เข้างาน / ขาดงาน</b> ' || pos._att_esc(sname) || E'\nกะ ' || to_char(p.start_t, 'HH24:MI') || '–' || to_char(p.end_t, 'HH24:MI') || ' วันที่ ' || to_char(p.day, 'DD/MM/YYYY')); sent := sent + 1;
      end if;
    end if;
  end loop;
  if extract(hour from now() at time zone 'Asia/Bangkok') >= (c ->> 'summary_hour')::int and coalesce((c -> 'notify' ->> 'summary')::boolean, true) then
    insert into pos.att_notified (key) values ('summary:' || y) on conflict do nothing;
    if found then
      select count(*) into tot from pos.staff s left join pos.att_profiles pf on pf.staff_id = s.id where s.active and s.role <> 'ADMIN' and not coalesce(pf.exempt, false);
      select count(distinct staff_id), count(*) filter (where late_min > 0), coalesce(sum(work_min), 0) into n_in, n_late, mins from pos.att_records where work_day = y;
      select count(*) into n_abs from pos.att_plans pp where pp.day = y and pp.kind = 'work' and not exists (select 1 from pos.att_records ar where ar.staff_id = pp.staff_id and ar.work_day = y);
      wage := 0;
      for r in select s.id, s.name from pos.staff s where exists (select 1 from pos.att_records q where q.staff_id = s.id and q.work_day = y and q.clock_out is not null) order by s.name loop
        est := pos._att_pay(r.id, y, y); wage := wage + (est ->> 'base')::numeric + (est ->> 'ot_pay')::numeric;
        lines := lines || E'\n• ' || pos._att_esc(r.name) || ' ' || ((est ->> 'reg_min')::int + (est ->> 'ot_paid_min')::int + (est ->> 'ot_pending_min')::int) / 60 || ' ชม. · ฿' || to_char((est ->> 'base')::numeric + (est ->> 'ot_pay')::numeric, 'FM999,999,990.00');
      end loop;
      perform pos._att_tg('summary', '📊 <b>สรุปการทำงานวันที่ ' || to_char(y, 'DD/MM/YYYY') || '</b>' || E'\nเข้างาน ' || n_in || '/' || tot || ' คน · สาย ' || n_late || ' · ขาด ' || n_abs
        || E'\nชั่วโมงรวม ' || (mins / 60) || ' ชม. ' || (mins % 60) || ' น. · ค่าแรงประมาณ ฿' || to_char(wage, 'FM999,999,990.00') || lines);
      sent := sent + 1;
    end if;
  end if;
  return jsonb_build_object('ok', true, 'sent', sent);
end $$;

-- ---------- สิทธิ์การเรียกใช้ ----------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'pos' and p.proname like 'att\_%' loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'pos' and p.proname like '\_att\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
grant execute on function pos._att_sale_ok(text, bigint) to authenticated;
grant execute on function pos._att_cfg() to authenticated;

alter table pos.sales add column if not exists beam_charge text;
-- ขายต้องอยู่ในกะ (ตรวจฝั่ง Backend เฉพาะเมื่อเปิดระบบลงเวลา) ที่เหลือเหมือนเดิมทุกอย่าง
create or replace function pos.create_sale(s jsonb) returns jsonb
language plpgsql set search_path = pos as $$
declare it jsonb;
begin
  if not pos.is_member() then raise exception 'not allowed'; end if;
  if not pos._att_sale_ok(s ->> 'staffId', (s ->> 'ts')::numeric::bigint) then raise exception 'ยังไม่ได้ลงเวลาเข้างาน — ขายไม่ได้'; end if;
  insert into pos.sales (bill_no, ts, day, staff, staff_id, shift_id, device, items, subtotal, discount, net, payment, paid, change, note, status, beam_charge)
  values (
    s->>'billNo', to_timestamp((s->>'ts')::numeric / 1000), (s->>'day')::date,
    s->>'staff', s->>'staffId', s->>'shiftId', s->>'device', s->'items',
    (s->>'subtotal')::numeric, (s->>'discount')::numeric, (s->>'net')::numeric,
    s->>'payment', (s->>'paid')::numeric, (s->>'change')::numeric, s->>'note', 'ok', s->>'beamCharge')
  on conflict (bill_no) do nothing;
  if not found then return jsonb_build_object('ok', true, 'duplicate', true); end if;
  for it in select value from jsonb_array_elements(s->'items') loop
    update pos.products set stock = stock - (it->>'qty')::numeric, updated_at = now() where id = it->>'id';
  end loop;
  return jsonb_build_object('ok', true);
end $$;
notify pgrst, 'reload schema';
