-- 구성원 전체 삭제 (관리자 비밀번호 확인). 서명 기록과 연수는 그대로 둔다.
create or replace function delete_all_staff(p_org_key text, p_pin text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  begin
    perform _check_admin_pin(p_org_key, p_pin);
  exception when others then
    return jsonb_build_object('success', false, 'needPin', true);
  end;

  delete from staff where org_key = p_org_key;
  return jsonb_build_object('success', true, 'staff', _staff_json(p_org_key));
end;
$$;

grant execute on function delete_all_staff(text, text) to anon, authenticated;

-- 부서명을 바꾸면 연수의 대상 부서·대상 인원에 적힌 부서명도 함께 바꾼다.
create or replace function rename_dept(p_org_key text, p_pin text, p_old_dept text, p_new_dept text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  begin
    perform _check_admin_pin(p_org_key, p_pin);
  exception when others then
    return jsonb_build_object('success', false, 'needPin', true);
  end;

  if coalesce(trim(p_new_dept), '') = '' then
    return jsonb_build_object('success', false, 'message', '새 부서명을 입력해 주세요.');
  end if;

  update staff set dept = trim(p_new_dept)
  where org_key = p_org_key and dept = coalesce(p_old_dept, '');

  update trainings set
    target_depts = (
      select coalesce(jsonb_agg(case when d = p_old_dept then trim(p_new_dept) else d end), '[]'::jsonb)
      from jsonb_array_elements_text(target_depts) as d
    ),
    target_persons = (
      select coalesce(jsonb_agg(case when x->>'dept' = p_old_dept
                                     then jsonb_set(x, '{dept}', to_jsonb(trim(p_new_dept))) else x end), '[]'::jsonb)
      from jsonb_array_elements(target_persons) as x
    )
  where org_key = p_org_key;

  return jsonb_build_object('success', true, 'staff', _staff_json(p_org_key));
end;
$$;
