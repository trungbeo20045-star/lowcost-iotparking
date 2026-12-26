-- CHECK-IN / CHECK-OUT và bảo trì. Ô 3-6 luôn ở trạng thái RESERVED.

do $$ begin
  if to_regprocedure('public.parking_confirm_window()') is null then
    execute $f$create function public.parking_confirm_window() returns interval language sql immutable as $x$ select interval '100 years' $x$ $f$;
  end if;
end $$;

create or replace function public.parking_gate_action(p_user_id uuid, p_action text, p_request_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_session public.parking_sessions%rowtype; v_res public.reservations%rowtype; v_spot public.parking_spots%rowtype;
  v_free integer; v_pending integer; v_cmd uuid; v_now timestamptz:=now(); v_result jsonb; v_existing jsonb; v_existing_user uuid;
begin
  if p_action not in ('CHECK_IN','CHECK_OUT') then raise exception 'INVALID_ACTION'; end if;
  if p_request_id is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
  perform pg_advisory_xact_lock(hashtextextended('gate-request:'||p_request_id::text,0));
  select result,user_id into v_existing,v_existing_user from public.parking_gate_requests where request_id=p_request_id;
  if found then
    if v_existing_user<>p_user_id then raise exception 'REQUEST_ID_REUSED'; end if;
    return v_existing;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('parking-user:'||p_user_id::text,0));
  if p_action='CHECK_IN' then
    if exists(select 1 from public.parking_sessions where user_id=p_user_id and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')) then raise exception 'ACTIVE_SESSION_EXISTS'; end if;
    select * into v_res from public.reservations where user_id=p_user_id and status in ('reserved','overtime') and coalesce(expires_at,expected_pickup_at+interval '15 minutes')>v_now order by reserved_at desc limit 1 for update;
    if not found then
      perform pg_advisory_xact_lock(hashtextextended('parking-capacity',0));
      select count(*) into v_free from public.parking_spots where logical_status='FREE' and physical_status='EMPTY';
      select count(*) into v_pending from public.parking_sessions where spot_number is null and status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED');
      if v_free-v_pending<=0 then raise exception 'PARKING_FULL'; end if;
    end if;
    insert into public.parking_sessions(user_id,reservation_id,status,checkin_at)
      values(p_user_id,case when v_res.id is null then null else v_res.id end,'CHECKED_IN',v_now) returning * into v_session;
    if v_res.id is not null then
      update public.reservations set checked_in_at=v_now where id=v_res.id;
      select * into v_spot from public.parking_spots where spot_number=v_res.spot_number for update;
      if v_spot.physical_status='OCCUPIED' then
        insert into public.parking_conflicts(spot_number,conflict_type,related_session_ids,details)
        values(v_res.spot_number,'RESERVED_SPOT_OCCUPIED',array[v_session.id],jsonb_build_object('occupied_since',v_spot.occupied_since,'occupied_detected_since',v_spot.physical_status_since,'reservation_user_id',p_user_id)) on conflict do nothing;
        update public.parking_conflicts set related_session_ids=(select array_agg(distinct x) from unnest(related_session_ids||array[v_session.id]) x)
          where spot_number=v_res.spot_number and conflict_type='RESERVED_SPOT_OCCUPIED' and status in ('OPEN','ACKNOWLEDGED');
        insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
          select p_user_id,'RESERVED_SPOT_OCCUPIED','Ô đỗ đã đặt đang bị chiếm',
            'Vị trí bạn đã đặt đang có xe. Bạn vẫn được CHECK-IN; vui lòng liên hệ quản lý để được đổi vị trí.',
            jsonb_build_object('spot_number',v_res.spot_number,'session_id',v_session.id,'occupied_since',v_spot.occupied_since),u.email
          from auth.users u where u.id=p_user_id
            and not exists(select 1 from public.parking_notifications n where n.user_id=p_user_id and n.notification_type='RESERVED_SPOT_OCCUPIED' and n.data->>'spot_number'=v_res.spot_number::text and n.created_at>now()-interval '10 minutes');
        insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
          select p.id,'MANAGER_CONFLICT','Khách CHECK-IN nhưng ô đã đặt đang bị chiếm',
            'Khách đã CHECK-IN vào bãi nhưng vị trí đặt trước đang OCCUPIED. Cần hỗ trợ đổi ô.',
            jsonb_build_object('spot_number',v_res.spot_number,'session_id',v_session.id,'user_id',p_user_id,'occupied_since',v_spot.occupied_since),u.email
          from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin')
            and not exists(select 1 from public.parking_notifications n where n.user_id=p.id and n.notification_type='MANAGER_CONFLICT' and n.data->>'spot_number'=v_res.spot_number::text and n.created_at>now()-interval '10 minutes');
      end if;
    end if;
  else
    select * into v_session from public.parking_sessions where user_id=p_user_id and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED') order by checkin_at desc limit 1 for update;
    if not found then raise exception 'NO_ACTIVE_SESSION'; end if;
    if v_session.spot_number is not null then
      select * into v_spot from public.parking_spots where spot_number=v_session.spot_number for update;
      if v_spot.physical_status<>'EMPTY' then
        if v_spot.physical_status='SENSOR_UNKNOWN' then raise exception 'SENSOR_UNAVAILABLE'; else raise exception 'VEHICLE_STILL_PRESENT'; end if;
      end if;
    end if;
    update public.parking_sessions set status='COMPLETED',checkout_at=v_now,
      checkout_note=case when v_session.spot_number is null then 'CHECKED_OUT_WITHOUT_CONFIRMED_LOCATION' else null end
      where id=v_session.id returning * into v_session;
    if v_session.spot_number is null then
      if v_session.reservation_id is not null then
        update public.reservations set status='completed',completed_at=now() where id=v_session.reservation_id;
        update public.parking_spots s
          set logical_status = case
            when s.spot_number = any(array[3,4,5,6]::smallint[]) then 'RESERVED'
            when exists(select 1 from public.reservations x where x.spot_number=s.spot_number and x.status in ('reserved','overtime')) then 'RESERVED'
            else 'FREE'
          end
          where s.spot_number=(select spot_number from public.reservations where id=v_session.reservation_id)
            and not exists(select 1 from public.parking_sessions ps where ps.spot_number=s.spot_number and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'));
      end if;
      insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
      values(p_user_id,'CHECKOUT_WITHOUT_LOCATION','parking_session',v_session.id::text,jsonb_build_object('note','Manager review required'));
      insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
        select p.id,'CHECKOUT_WITHOUT_LOCATION','Khách rời bãi chưa xác nhận vị trí',
          'Một tài khoản CHECK-OUT khi chưa xác nhận vị trí đỗ. Vui lòng kiểm tra lịch sử.',
          jsonb_build_object('session_id',v_session.id,'user_id',p_user_id),u.email
        from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
    end if;
  end if;
  insert into public.esp_commands(command_type,payload,status,idempotency_key)
  values('OPEN_GATE',jsonb_build_object('action',p_action,'session_id',v_session.id,'user_id',p_user_id,'auto_close_seconds',5),'pending',p_action||':'||v_session.id::text)
  on conflict(idempotency_key) where idempotency_key is not null do update set idempotency_key=excluded.idempotency_key
  returning id into v_cmd;
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
  values(p_user_id,p_action,'parking_session',v_session.id::text,jsonb_build_object('command_id',v_cmd));
  v_result:=jsonb_build_object('request_id',p_request_id,'action',p_action,'session',to_jsonb(v_session),'command_id',v_cmd,'gate_status','QUEUED',
    'message',case when p_action='CHECK_IN' then 'Xác thực thành công. Đang gửi lệnh mở barie.' else 'Đủ điều kiện ra bãi. Đang gửi lệnh mở barie.' end);
  insert into public.parking_gate_requests(request_id,user_id,action,result) values(p_request_id,p_user_id,p_action,v_result);
  return v_result;
end; $$;
revoke all on function public.parking_gate_action(uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.parking_gate_action(uuid,text,uuid) to service_role;

create or replace function public.run_parking_maintenance()
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  r record;
  n_expired integer := 0;
  n_unknown integer := 0;
  n_conflicts integer := 0;
  v_pinned smallint[] := array[3,4,5,6]::smallint[];
begin
  perform pg_advisory_xact_lock(hashtextextended('parking-maintenance',0));

  for r in
    update public.reservations
    set status='expired'
    where status in ('reserved','overtime')
      and checked_in_at is null
      and coalesce(expires_at,expected_pickup_at+interval '15 minutes')<=now()
      and not (spot_number = any(v_pinned))
    returning *
  loop
    n_expired:=n_expired+1;
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select r.user_id,'RESERVATION_EXPIRED','Đặt chỗ đã hết hạn','Thời gian giữ chỗ đã kết thúc vì bạn chưa CHECK-IN.',
        jsonb_build_object('reservation_id',r.id,'spot_number',r.spot_number),u.email
      from auth.users u where u.id=r.user_id;
  end loop;

  update public.parking_spots s
  set logical_status='FREE'
  where s.logical_status='RESERVED'
    and not (s.spot_number = any(v_pinned))
    and not exists(
      select 1 from public.reservations rv
      where rv.spot_number=s.spot_number and rv.status in ('reserved','overtime')
    );

  for r in
    update public.parking_spots
    set physical_status='SENSOR_UNKNOWN',physical_status_since=null,hardware_status='unknown',candidate_status=null,candidate_count=0
    where last_sensor_at is not null and last_sensor_at<now()-interval '30 seconds' and physical_status<>'SENSOR_UNKNOWN'
    returning *
  loop
    n_unknown:=n_unknown+1;
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select p.id,'SENSOR_UNKNOWN','Mất kết nối cảm biến vị trí',
        'Cảm biến của một vị trí không gửi dữ liệu quá 30 giây. Vị trí được chuyển SENSOR_UNKNOWN và không tự giải phóng.',
        jsonb_build_object('spot_number',r.spot_number,'last_sensor_at',r.last_sensor_at),u.email
      from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
  end loop;

  for r in
    update public.parking_sessions
    set status='ENTRY_NOT_CONFIRMED'
    where status='CHECKED_IN' and checkin_at<=now()-public.parking_confirm_window()
    returning *
  loop
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select p.id,'ENTRY_NOT_CONFIRMED','Lượt vào bãi chưa xác nhận vị trí',
        'Một phiên CHECK-IN đã quá 10 phút nhưng chưa xác nhận vị trí. Vui lòng kiểm tra và hỗ trợ; đây không phải kết luận vi phạm.',
        jsonb_build_object('session_id',r.id,'checkin_at',r.checkin_at,'user_id',r.user_id),u.email
      from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
    insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
      values(r.user_id,'ENTRY_NOT_CONFIRMED','parking_session',r.id::text,jsonb_build_object('note','Manager review required; not a violation finding'));
  end loop;

  -- Open conflicts for unassigned occupied spots after 30 seconds.
  for r in
    select s.* from public.parking_spots s
    where s.physical_status='OCCUPIED' and coalesce(s.occupied_since,s.physical_status_since) is not null
      and coalesce(s.occupied_since,s.physical_status_since)<=now()-interval '30 seconds'
      and not exists(select 1 from public.parking_sessions ps where ps.spot_number=s.spot_number and ps.status='LOCATION_CONFIRMED')
      and not exists(select 1 from public.parking_sessions ps where ps.status='CHECKED_IN' and ps.checkin_at<=coalesce(s.occupied_since,s.physical_status_since) and ps.checkin_at>=coalesce(s.occupied_since,s.physical_status_since)-public.parking_confirm_window() and now()<=ps.checkin_at+public.parking_confirm_window())
  loop
    insert into public.parking_conflicts(spot_number,conflict_type,details,related_session_ids)
    values(r.spot_number,
      case when exists(select 1 from public.parking_sessions ps where ps.spot_number=r.spot_number and ps.status='COMPLETED' and ps.checkout_at>=coalesce(r.occupied_since,r.physical_status_since)) then 'VEHICLE_AFTER_CHECKOUT'
           when exists(select 1 from public.reservations rv where rv.spot_number=r.spot_number and rv.status in ('reserved','overtime')) then 'RESERVED_SPOT_OCCUPIED'
           else 'UNKNOWN_VEHICLE' end,
      jsonb_build_object('occupied_since',r.occupied_since,'occupied_detected_since',r.physical_status_since,
        'completed_sessions',(select coalesce(jsonb_agg(jsonb_build_object('session_id',ps.id,'checkout_at',ps.checkout_at)),'[]'::jsonb) from public.parking_sessions ps where ps.spot_number=r.spot_number and ps.status='COMPLETED'),
        'related_checkins',(select coalesce(jsonb_agg(jsonb_build_object('session_id',ps.id,'user_id',ps.user_id,'checkin_at',ps.checkin_at,'license_plate',p.license_plate)),'[]'::jsonb)
          from public.parking_sessions ps left join public.profiles p on p.id=ps.user_id
          where ps.status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED') and ps.spot_number is null
            and ps.checkin_at<=coalesce(r.occupied_since,r.physical_status_since) and ps.checkin_at>=coalesce(r.occupied_since,r.physical_status_since)-public.parking_confirm_window())),
      coalesce((select array_agg(ps.id) from public.parking_sessions ps where ps.status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED') and ps.spot_number is null
        and ps.checkin_at<=coalesce(r.occupied_since,r.physical_status_since) and ps.checkin_at>=coalesce(r.occupied_since,r.physical_status_since)-public.parking_confirm_window()),'{}'::uuid[]))
      on conflict do nothing;
    if found then
      n_conflicts:=n_conflicts+1;
      insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
        select p.id,'PARKING_CONFLICT','Phát hiện xung đột tại bãi xe',
          'Hệ thống phát hiện ô có xe nhưng chưa có phiên gửi xe xác nhận. Vui lòng kiểm tra và ghi nhận hướng xử lý.',
          jsonb_build_object('spot_number',r.spot_number,'occupied_since',r.occupied_since),u.email
        from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
    end if;
  end loop;

  if (select count(*) from public.parking_spots where physical_status='OCCUPIED') >
     (select count(*) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'))
     and not exists(select 1 from public.parking_conflicts where conflict_type='OCCUPANCY_MISMATCH' and status in ('OPEN','ACKNOWLEDGED')) then
    insert into public.parking_conflicts(spot_number,conflict_type,details,related_session_ids)
      values(null,'OCCUPANCY_MISMATCH',jsonb_build_object(
        'occupied_spots',(select count(*) from public.parking_spots where physical_status='OCCUPIED'),
        'active_sessions',(select count(*) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'))),
        coalesce((select array_agg(id) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')),'{}'::uuid[])) on conflict do nothing;
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select p.id,'OCCUPANCY_MISMATCH','Chênh lệch số xe và phiên gửi xe',
        'Số ô OCCUPIED lớn hơn số phiên đang hoạt động. Cần kiểm tra khả năng xe đi theo đuôi.',
        jsonb_build_object('occupied_spots',(select count(*) from public.parking_spots where physical_status='OCCUPIED'),
          'active_sessions',(select count(*) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'))),u.email
      from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
  end if;

  -- A completed session's bay is released only after EMPTY has been stable for 15 seconds.
  update public.parking_spots s
  set logical_status = case
    when s.spot_number = any(v_pinned) then 'RESERVED'
    when exists(select 1 from public.reservations rv where rv.spot_number=s.spot_number and rv.status in ('reserved','overtime')) then 'RESERVED'
    else 'FREE'
  end
  where s.logical_status='IN_USE' and s.physical_status='EMPTY' and (s.empty_since is null or s.empty_since<=now()-interval '15 seconds')
    and not exists(select 1 from public.parking_sessions ps where ps.spot_number=s.spot_number and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'));

  -- Giữ RESERVED cho các ô 3, 4, 5, 6 nếu không có phiên active đang giữ
  update public.parking_spots s
  set logical_status='RESERVED'
  where s.spot_number = any(v_pinned)
    and not exists(select 1 from public.parking_sessions ps where ps.spot_number=s.spot_number and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'));

  return jsonb_build_object('expired_reservations',n_expired,'sensor_unknown',n_unknown,'new_conflicts',n_conflicts);
end; $$;
revoke all on function public.run_parking_maintenance() from public,anon,authenticated;
grant execute on function public.run_parking_maintenance() to service_role;

update public.parking_spots set logical_status='RESERVED'
where spot_number = any(array[3,4,5,6]::smallint[])
  and not exists(select 1 from public.parking_sessions ps where ps.spot_number=parking_spots.spot_number
    and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'));
