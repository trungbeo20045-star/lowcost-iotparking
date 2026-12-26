-- CHỈ DÙNG CHO DEMO. Không chạy trên hệ thống thật.
-- Tạo 3 tài khoản test1, test2, test3, mật khẩu "123".
-- Chạy lại cũng được, mật khẩu sẽ được đặt lại.
create extension if not exists pgcrypto;
do $$
declare uid uuid; ten text; em text;
begin
  foreach ten in array array['test1','test2','test3'] loop
    em := ten || '@hikari.local';
    select id into uid from auth.users where email = em;
    if uid is null then
      uid := gen_random_uuid();
      insert into auth.users(instance_id,id,aud,role,email,encrypted_password,email_confirmed_at,
        raw_app_meta_data,raw_user_meta_data,created_at,updated_at,
        confirmation_token,recovery_token,email_change,email_change_token_new)
      values('00000000-0000-0000-0000-000000000000',uid,'authenticated','authenticated',em,
        crypt('123',gen_salt('bf')),now(),'{"provider":"email","providers":["email"]}',
        jsonb_build_object('display_name',ten),now(),now(),'','','','');
      insert into auth.identities(id,user_id,provider_id,identity_data,provider,last_sign_in_at,created_at,updated_at)
      values(gen_random_uuid(),uid,uid::text,
        jsonb_build_object('sub',uid::text,'email',em,'email_verified',true),'email',now(),now(),now());
    else
      update auth.users set encrypted_password=crypt('123',gen_salt('bf')),
        email_confirmed_at=coalesce(email_confirmed_at,now()) where id=uid;
    end if;
    insert into public.profiles(id,email,display_name) values(uid,em,ten)
      on conflict (id) do update set display_name=excluded.display_name;
  end loop;
end $$;
