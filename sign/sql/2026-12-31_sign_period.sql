-- 2026-12-31: 서명 가능 시간 대신 '서명 받는 기간'. 서명 기록의 날짜는 항상 연수일.
alter table trainings add column if not exists sign_start date;
alter table trainings add column if not exists sign_end   date;
update trainings set start_time = null, end_time = null;

create or replace function _sign_open(p_date text, p_start date, p_end date, p_today text)
returns boolean language sql immutable set search_path = public as $$
  select case
    when p_date = '매일' then true
    when p_date ~ '^\d{4}-\d{2}-\d{2}$'
      then p_today::date between coalesce(p_start, p_date::date) and coalesce(p_end, p_date::date)
    else false
  end;
$$;

drop function if exists save_training(text, text, bigint, text, text, text, boolean, text, text, text, jsonb, jsonb);

create or replace function get_page_data(p_org_key text, p_token text default null, p_pin text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inst institutions;
  v_today text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD');
begin
  select * into v_inst from institutions where org_key = p_org_key;
  if not found then
    return jsonb_build_object('orgName','','subTitle','','staff','[]'::jsonb,'trainings','[]'::jsonb,'notice','','brandColor','','printPinSet',false);
  end if;

  if v_inst.qr_rotate_daily
     and not (v_inst.admin_pin <> '' and coalesce(p_pin, '') = v_inst.admin_pin)
     and coalesce(p_token, '') <> _qr_token_for(p_org_key, v_today) then
    return jsonb_build_object('qrExpired', true, 'orgName', v_inst.org_name);
  end if;

  return jsonb_build_object(
    'orgName',     v_inst.org_name,
    'subTitle',    v_inst.sub_title,
    'deptList',    v_inst.dept_list,
    'notice',      v_inst.notice,
    'brandColor',  v_inst.brand_color,
    'printPinSet', (v_inst.admin_pin <> ''),
    'qrRotateDaily', v_inst.qr_rotate_daily,
    'staff', (
      select coalesce(jsonb_agg(jsonb_build_object('dept', dept, 'name', name) order by id), '[]'::jsonb)
      from staff where org_key = p_org_key
    ),
    'trainings', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'title', title, 'content', content,
        'startTime', to_char(start_time, 'HH24:MI'), 'endTime', to_char(end_time, 'HH24:MI'),
        'targetType', target_type, 'targetDepts', target_depts, 'targetPersons', target_persons,
        'signDate', case when training_date = '매일' then v_today else training_date end
      ) order by sort_order, id), '[]'::jsonb)
      from trainings
      where org_key = p_org_key and active
        and _sign_open(training_date, sign_start, sign_end, v_today)
    )
  );
end;
$$;

create or replace function _trainings_json(p_org_key text)
returns jsonb
language sql
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'active', active, 'title', title, 'content', content, 'date', training_date,
    'signStart', to_char(sign_start, 'YYYY-MM-DD'), 'signEnd', to_char(sign_end, 'YYYY-MM-DD'),
    'startTime', to_char(start_time, 'HH24:MI'), 'endTime', to_char(end_time, 'HH24:MI'),
    'targetType', target_type, 'targetDepts', target_depts, 'targetPersons', target_persons
  ) order by sort_order, id), '[]'::jsonb)
  from trainings where org_key = p_org_key;
$$;

create or replace function submit_signature(
  p_org_key text, p_sign_date date, p_sign_time time,
  p_training_title text, p_department text, p_name text,
  p_image_file_id text, p_image_url text,
  p_token text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD');
  v_date  text;
  v_sign_date date := p_sign_date;
  v_rotate boolean;
begin
  select qr_rotate_daily into v_rotate from institutions where org_key = p_org_key;
  if v_rotate and coalesce(p_token, '') <> _qr_token_for(p_org_key, v_today) then
    return jsonb_build_object('success', false, 'qrExpired', true,
      'message', '이 QR/링크가 만료되었습니다. 최신 QR로 다시 접속한 뒤 서명해 주세요.');
  end if;

  -- 서명 기록의 날짜는 제출한 날이 아니라 연수일로 남긴다 (등록부·중복 검사 기준)
  select training_date into v_date
  from trainings
  where org_key = p_org_key and title = p_training_title and active
    and _sign_open(training_date, sign_start, sign_end, v_today)
  order by (training_date = p_sign_date::text) desc, training_date desc
  limit 1;

  if v_date is null then
    if exists (select 1 from trainings where org_key = p_org_key and title = p_training_title) then
      return jsonb_build_object('success', false, 'timeBlocked', true,
        'message', '[' || p_training_title || '] 지금은 서명 기간이 아닙니다.');
    end if;
  else
    v_sign_date := case when v_date = '매일' then v_today::date else v_date::date end;
  end if;

  insert into signatures (org_key, sign_date, sign_time, training_title, department, name, image_file_id, image_url)
  values (p_org_key, v_sign_date, p_sign_time, p_training_title, p_department, p_name, p_image_file_id, p_image_url);
  return jsonb_build_object('success', true);
exception
  when unique_violation then
    return jsonb_build_object('success', false, 'duplicate', true,
      'message', '[' || p_training_title || '] ' || p_name || '님은 이미 서명을 완료하셨습니다.');
end;
$$;

create or replace function save_training(
  p_org_key text, p_pin text, p_id bigint,
  p_title text, p_content text, p_date text, p_active boolean,
  p_start_time text default null, p_end_time text default null,
  p_target_type text default 'all', p_target_depts jsonb default '[]'::jsonb,
  p_target_persons jsonb default '[]'::jsonb,
  p_sign_start text default null, p_sign_end text default null,
  p_move_records boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_start time;
  v_end   time;
  v_target_type    text;
  v_target_depts   jsonb;
  v_target_persons jsonb;
  v_from date;
  v_to   date;
  v_old  trainings;
begin
  begin
    perform _check_admin_pin(p_org_key, p_pin);
  exception when others then
    return jsonb_build_object('success', false, 'needPin', true);
  end;

  if coalesce(trim(p_title), '') = '' then
    return jsonb_build_object('success', false, 'message', '연수명을 입력해 주세요.');
  end if;
  if coalesce(trim(p_date), '') = '' then
    return jsonb_build_object('success', false, 'message', '연수 날짜를 선택해 주세요.');
  end if;

  begin
    v_start := nullif(trim(p_start_time), '')::time;
    v_end   := nullif(trim(p_end_time), '')::time;
  exception when others then
    return jsonb_build_object('success', false, 'message', '서명 가능 시간 형식이 올바르지 않습니다.');
  end;

  v_target_type := case when p_target_type in ('dept', 'person') then p_target_type else 'all' end;
  v_target_depts := case when v_target_type = 'dept' and jsonb_typeof(p_target_depts) = 'array'
                          then p_target_depts else '[]'::jsonb end;
  v_target_persons := case when v_target_type = 'person' and jsonb_typeof(p_target_persons) = 'array'
                            then p_target_persons else '[]'::jsonb end;
  if v_target_type = 'dept' and jsonb_array_length(v_target_depts) = 0 then
    return jsonb_build_object('success', false, 'message', '연수 대상 부서를 선택해 주세요.');
  end if;
  if v_target_type = 'person' and jsonb_array_length(v_target_persons) = 0 then
    return jsonb_build_object('success', false, 'message', '연수 대상 인원을 선택해 주세요.');
  end if;

  if p_date <> '매일' then
    begin
      v_from := coalesce(nullif(trim(p_sign_start), '')::date, p_date::date);
      v_to   := coalesce(nullif(trim(p_sign_end), '')::date, p_date::date);
    exception when others then
      return jsonb_build_object('success', false, 'message', '날짜 형식이 올바르지 않습니다.');
    end;
    if v_to < v_from then
      return jsonb_build_object('success', false, 'message', '서명 마감일이 시작일보다 빨라요.');
    end if;
  end if;

  -- 연수일이나 연수명을 고치면서 '기록도 옮기기'를 확인한 경우
  if p_id is not null and p_move_records then
    select * into v_old from trainings where id = p_id and org_key = p_org_key;
    if found and v_old.training_date <> '매일' and p_date <> '매일' then
      update signatures s set training_title = p_title, sign_date = p_date::date
      where s.org_key = p_org_key and s.training_title = v_old.title and s.sign_date = v_old.training_date::date
        and not exists (select 1 from signatures x where x.org_key = p_org_key and x.training_title = p_title
                        and x.sign_date = p_date::date and x.name = s.name and x.id <> s.id);
    end if;
  end if;

  if p_id is null then
    insert into trainings (org_key, active, title, content, training_date, start_time, end_time, target_type, target_depts, target_persons, sign_start, sign_end, sort_order)
    values (
      p_org_key, coalesce(p_active, true), p_title, coalesce(p_content,''), p_date, v_start, v_end,
      v_target_type, v_target_depts, v_target_persons, v_from, v_to,
      coalesce((select max(sort_order) from trainings where org_key = p_org_key), 0) + 1
    );
  else
    update trainings set
      active = coalesce(p_active, true),
      title = p_title,
      content = coalesce(p_content, ''),
      training_date = p_date,
      target_type = v_target_type,
      target_depts = v_target_depts,
      target_persons = v_target_persons,
      start_time = v_start,
      end_time = v_end,
      sign_start = coalesce(v_from, sign_start),
      sign_end = coalesce(v_to, sign_end)
    where id = p_id and org_key = p_org_key;
  end if;

  return jsonb_build_object('success', true, 'trainings', _trainings_json(p_org_key));
end;
$$;

grant execute on function save_training(text, text, bigint, text, text, text, boolean, text, text, text, jsonb, jsonb, text, text, boolean) to anon, authenticated;
notify pgrst, 'reload schema';
