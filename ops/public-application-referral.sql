-- Optional public application referrals only. No historical payroll backfill.
ALTER TABLE public.referral_commissions ADD COLUMN IF NOT EXISTS application_referral boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.public_installation_referral_options()
RETURNS TABLE(referral_key text,display_name text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
 SELECT pg_catalog.md5(sp.user_id::text || ':tgph-public-referral-v1'),sp.full_name
 FROM public.staff_profiles sp
 WHERE sp.active AND sp.role IN ('EMPLOYEE','ADMIN') AND nullif(btrim(sp.employee_id),'') IS NOT NULL
 AND nullif(btrim(sp.full_name),'') IS NOT NULL
 ORDER BY sp.full_name,sp.user_id
$$;

CREATE OR REPLACE FUNCTION public.public_record_installation_referral(p_request_id text,p_ticket_no text,p_referral_key text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_ticket public.support_tickets%ROWTYPE; v_emp text;v_name text;v_id bigint;v_existing public.referral_commissions%ROWTYPE;
BEGIN
 IF p_request_id IS NULL OR p_request_id !~ '^[A-Za-z0-9_-]{12,120}$'
 OR p_ticket_no IS NULL OR p_ticket_no !~ '^TKT-[0-9]{8}-[0-9]{5,}$'
 OR p_referral_key IS NULL OR p_referral_key !~ '^[0-9a-f]{32}$' THEN
   RAISE EXCEPTION 'Invalid application referral request';
 END IF;
 SELECT * INTO v_ticket FROM public.support_tickets WHERE ticket_no=p_ticket_no
 AND created_by='Public New Client Registration'
 AND created_at>=timestamptz '2026-12-06 00:00:00+08'
 AND created_at>=now()-interval '24 hours'
 AND strpos(coalesce(admin_remarks,''),'. Public Request ID: '||p_request_id||E'\nService Terms: ACCEPTED')>0
 FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Matching application not found'; END IF;
 SELECT sp.employee_id,sp.full_name INTO v_emp,v_name FROM public.staff_profiles sp
 WHERE sp.active AND sp.role IN ('EMPLOYEE','ADMIN') AND nullif(btrim(sp.employee_id),'') IS NOT NULL
 AND pg_catalog.md5(sp.user_id::text || ':tgph-public-referral-v1')=p_referral_key;
 IF NOT FOUND THEN RAISE EXCEPTION 'Selected referral is no longer available'; END IF;
 SELECT * INTO v_existing FROM public.referral_commissions WHERE ticket_no=p_ticket_no;
 IF FOUND THEN
   IF v_existing.application_referral AND EXISTS(SELECT 1 FROM public.referral_employee_shares s WHERE s.referral_id=v_existing.id AND s.employee_id=v_emp) THEN
     RETURN jsonb_build_object('ok',true,'saved',true);
   END IF;
   RAISE EXCEPTION 'Referral already recorded; contact the office if a correction is necessary';
 END IF;
 IF v_ticket.client_account_no IS NOT NULL OR lower(coalesce(v_ticket.status,'')) NOT IN ('new','pending','open') THEN
   RAISE EXCEPTION 'Application has already been processed; contact the office';
 END IF;
 INSERT INTO public.referral_commissions(ticket_no,referral_type,total_fee,status,application_referral)
 VALUES(p_ticket_no,'EMPLOYEE',200,'PENDING_INSTALLATION',true) RETURNING id INTO v_id;
 INSERT INTO public.referral_employee_shares(referral_id,employee_id,employee_name,share_amount)
 VALUES(v_id,v_emp,v_name,200);
 RETURN jsonb_build_object('ok',true,'saved',true);
END $$;

REVOKE ALL ON FUNCTION public.public_installation_referral_options() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.public_record_installation_referral(text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.public_installation_referral_options() TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.public_record_installation_referral(text,text,text) TO anon,authenticated;

CREATE OR REPLACE FUNCTION public.save_installation_referral(p_ticket_no text, p_referral_type text, p_employee_ids text[] DEFAULT '{}'::text[], p_other_referrer_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
declare
  v_role text; v_type text:=upper(trim(coalesce(p_referral_type,''))); v_id bigint; v_count int; v_each numeric(12,2); r record; v_account text; v_install date;
begin
  select upper(role) into v_role from public.staff_profiles where user_id=auth.uid() and active=true limit 1;
  if coalesce(v_role,'') not in ('OWNER','ADMIN','EMPLOYEE') then raise exception 'Active staff access required.'; end if;
  if v_type not in ('EMPLOYEE','OTHER') then raise exception 'Referral type must be EMPLOYEE or OTHER.'; end if;
  if nullif(trim(p_ticket_no),'') is null then raise exception 'Ticket number is required.'; end if;
  select client_account_no into v_account from public.support_tickets where ticket_no=trim(p_ticket_no) for update;
  if not found then raise exception 'Ticket not found.'; end if;
  -- Public application attribution is immutable here; staff retries must not reprice or delete it.
  if exists(select 1 from public.referral_commissions where ticket_no=trim(p_ticket_no) and application_referral) then
    return (select jsonb_build_object('ok',true,'referral_id',id,'type',referral_type,'total_fee',total_fee,'application_referral_locked',true)
      from public.referral_commissions where ticket_no=trim(p_ticket_no));
  end if;
  if v_account is not null then select installation_date into v_install from public.clients where account_no=v_account limit 1; end if;
  if v_type='EMPLOYEE' then
    select count(distinct x) into v_count from unnest(coalesce(p_employee_ids,'{}'::text[])) x where nullif(trim(x),'') is not null;
    if v_count<1 then raise exception 'Select at least one employee referrer.'; end if;
  else
    if nullif(trim(p_other_referrer_name),'') is null then raise exception 'Referrer name is required for Others.'; end if;
    v_count:=0;
  end if;
  insert into public.referral_commissions(ticket_no,account_no,referral_type,other_referrer_name,total_fee,installation_date,status,updated_at)
  values(trim(p_ticket_no),v_account,v_type,case when v_type='OTHER' then trim(p_other_referrer_name) end,case when v_type='EMPLOYEE' then 300 else 200 end,v_install,case when v_install is null then 'PENDING_INSTALLATION' else 'WAITING_FULL_BILL_1' end,now())
  on conflict(ticket_no) do update set account_no=coalesce(excluded.account_no,public.referral_commissions.account_no),referral_type=excluded.referral_type,other_referrer_name=excluded.other_referrer_name,total_fee=excluded.total_fee,installation_date=coalesce(excluded.installation_date,public.referral_commissions.installation_date),updated_at=now()
  returning id into v_id;
  delete from public.referral_employee_shares where referral_id=v_id;
  if v_type='EMPLOYEE' then
    v_each:=round(300.0/v_count,2);
    for r in select sp.employee_id,sp.full_name from public.staff_profiles sp where sp.active=true and sp.role='EMPLOYEE' and sp.employee_id=any(p_employee_ids) loop
      insert into public.referral_employee_shares(referral_id,employee_id,employee_name,share_amount) values(v_id,r.employee_id,r.full_name,v_each);
    end loop;
    -- keep total exactly 300 by applying any rounding remainder to the first share
    update public.referral_employee_shares s set share_amount=s.share_amount+(300-(select coalesce(sum(share_amount),0) from public.referral_employee_shares where referral_id=v_id)) where s.id=(select min(id) from public.referral_employee_shares where referral_id=v_id);
  end if;
  return jsonb_build_object('ok',true,'referral_id',v_id,'type',v_type,'total_fee',case when v_type='EMPLOYEE' then 300 else 200 end);
end $function$;
CREATE OR REPLACE FUNCTION public.sync_qualified_referrals_to_payroll()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r record; v_ps text; v_count int:=0;
begin
  for r in
    select s.id,s.employee_id,s.employee_name,s.share_amount,c.id referral_id,c.ticket_no,c.account_no,c.qualified_at,c.application_referral
    from public.referral_employee_shares s join public.referral_commissions c on c.id=s.referral_id
    where c.status='QUALIFIED' and s.payroll_status='PENDING'
    order by c.qualified_at,s.id FOR UPDATE OF s,c SKIP LOCKED
  loop
    select p.payslip_id into v_ps from public.app_payslips p
    where p.employee_id=r.employee_id and p.workflow_status='DRAFT' and p.salary_date >= (r.qualified_at at time zone 'Asia/Manila')::date
    and (not r.application_referral or (p.payment_status='UNPAID' and p.period_start > (r.qualified_at at time zone 'Asia/Manila')::date))
    order by p.salary_date,p.payslip_id limit 1 for update;
    if v_ps is not null then
      update public.app_payslips p set additional_pay=coalesce(p.additional_pay,0)+r.share_amount,gross_pay=coalesce(p.gross_pay,0)+r.share_amount,net_pay=coalesce(p.net_pay,0)+r.share_amount,remarks=concat_ws(E'\n',nullif(p.remarks,''),'Referral Incentive: '||coalesce(r.account_no,r.ticket_no)||' ₱'||to_char(r.share_amount,'FM999999990.00')),updated_at=now() where p.payslip_id=v_ps;
      update public.referral_employee_shares set payroll_status='CREDITED',payslip_id=v_ps,credited_at=now(),updated_at=now() where id=r.id;
      v_count:=v_count+1;
    end if;
  end loop;
  return v_count;
end $function$;
NOTIFY pgrst, 'reload schema';
