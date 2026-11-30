-- 0308: 修复坚持系列勋章重复发放 + 历史数据回溯
--
-- 问题：原判定用 floor(连续天数 / 阈值) 计算应发数量，
--       21 连续天会给 3 枚「一周坚持之星」，造成低阶勋章重复发放、奖励重复。
--
-- 新规则（仅坚持系列 streak 生效）：
--   同一条连续打卡链，每个档位最多发 1 枚；
--   链长达 7/14/21 天分别解锁 一周 / 双周 / 三周，高阶不再补发低阶；
--   打卡中断后链重置，新链重新从一周坚持之星开始；
--   不同任务相互独立。
--   即：应发数量 = 连续段中「长度 >= 阈值」的段数。

-- ============================================================
-- 1. 修正发奖判定
-- ============================================================
create or replace function public.sync_member_medals(p_member_id uuid)
returns int
language plpgsql security definer as $$
declare
  v_family uuid;
  v_task record;
  v_medal record;
  v_stats record;
  v_total int;
  v_target int;
  v_current int;
  v_existing int;
  v_day date;
  v_day_count int;
  v_awards int := 0;
begin
  select family_id into v_family from public.members where id = p_member_id;
  if v_family is null then return 0; end if;

  -- ---------- 连续打卡：每条连续链每档位最多 1 枚 ----------
  for v_task in
    select t.id
    from public.tasks t
    where t.family_id = v_family
      and array_length(coalesce(t.repeat_days, array[]::int[]), 1) is not null
      and exists (
        select 1 from public.coin_records cr
        where cr.member_id = p_member_id and cr.category = 'task' and cr.ref_id = t.id
      )
  loop
    select * into v_stats from public.calc_task_streak(v_task.id, p_member_id);

    for v_medal in
      select * from public.medals
      where family_id = v_family and is_active and series = 'streak'
    loop
      -- 该任务应获得数量：连续段中达到阈值的段数（每段最多 1 枚）
      select count(*) into v_target
      from unnest(coalesce(v_stats.segments, array[]::int[])) s
      where s >= greatest(v_medal.threshold, 1);

      select count(*) into v_existing
      from public.medal_awards a
      where a.member_id = p_member_id
        and a.medal_id = v_medal.id
        and a.award_key like 'streak:' || v_task.id || ':%';

      while v_existing < v_target loop
        v_existing := v_existing + 1;
        if public.award_medal(
          p_member_id, v_medal.id,
          'streak:' || v_task.id || ':n' || v_existing
        ) then
          v_awards := v_awards + 1;
        end if;
      end loop;
    end loop;
  end loop;

  -- ---------- 分类集齐 ----------
  for v_medal in
    select * from public.medals
    where family_id = v_family and is_active and series = 'collect'
  loop
    select count(*) into v_total
    from public.coin_records cr
    join public.tasks t on t.id = cr.ref_id
    where cr.member_id = p_member_id
      and cr.category = 'task'
      and t.subcategory = v_medal.subcategory;

    v_target := floor(coalesce(v_total, 0) / greatest(v_medal.threshold, 1));
    select coalesce(m.count, 0) into v_current
    from public.member_medals m
    where m.member_id = p_member_id and m.medal_id = v_medal.id;
    v_current := coalesce(v_current, 0);

    while v_current < v_target loop
      v_current := v_current + 1;
      if public.award_medal(p_member_id, v_medal.id, 'collect:' || v_current) then
        v_awards := v_awards + 1;
      end if;
    end loop;
  end loop;

  -- ---------- 当日活跃 ----------
  for v_medal in
    select * from public.medals
    where family_id = v_family and is_active and series = 'daily'
  loop
    for v_day, v_day_count in
      select (cr.created_at at time zone 'Asia/Shanghai')::date as d, count(*)
      from public.coin_records cr
      where cr.member_id = p_member_id and cr.category = 'task'
      group by 1
      having count(*) >= v_medal.threshold
    loop
      if public.award_medal(p_member_id, v_medal.id, 'daily:' || v_day) then
        v_awards := v_awards + 1;
      end if;
    end loop;
  end loop;

  return v_awards;
end;
$$;

-- ============================================================
-- 2. 历史多余勋章回收
--    保留每个任务最早的合规勋章，回收多出的低阶勋章及其奖励
-- ============================================================
do $$
declare
  v_member record;
  v_task record;
  v_medal record;
  v_stats record;
  v_desired int;
  v_existing int;
  v_excess int;
  v_award record;
  v_bal int;
  v_cards int;
begin
  for v_member in
    select distinct a.member_id
    from public.medal_awards a
    join public.medals md on md.id = a.medal_id
    where md.series = 'streak'
  loop
    for v_task in
      select t.id, t.family_id
      from public.tasks t
      where t.family_id = (select family_id from public.members where id = v_member.member_id)
        and array_length(coalesce(t.repeat_days, array[]::int[]), 1) is not null
    loop
      select * into v_stats from public.calc_task_streak(v_task.id, v_member.member_id);

      for v_medal in
        select * from public.medals
        where family_id = v_task.family_id and series = 'streak'
      loop
        select count(*) into v_desired
        from unnest(coalesce(v_stats.segments, array[]::int[])) s
        where s >= greatest(v_medal.threshold, 1);

        select count(*) into v_existing
        from public.medal_awards a
        where a.member_id = v_member.member_id
          and a.medal_id = v_medal.id
          and a.award_key like 'streak:' || v_task.id || ':%';

        if v_existing > v_desired then
          v_excess := v_existing - v_desired;
          v_cards := 0;

          for v_award in
            select a.id, a.reward_purchase_id, coalesce(a.reward_stars, 0) as reward_stars
            from public.medal_awards a
            where a.member_id = v_member.member_id
              and a.medal_id = v_medal.id
              and a.award_key like 'streak:' || v_task.id || ':%'
            order by a.created_at desc
            limit v_excess
          loop
            -- 收回特权卡奖励（未使用的作废）
            if v_award.reward_purchase_id is not null then
              update public.purchases
              set status = 'cancelled'
              where id = v_award.reward_purchase_id and status = 'pending';
              if found then v_cards := v_cards + 1; end if;
            end if;

            -- 收回星光奖励（如已发放）
            if v_award.reward_stars > 0 then
              update public.members
              set star_value = greatest(coalesce(star_value, 0) - v_award.reward_stars, 0),
                  updated_at = now()
              where id = v_member.member_id
              returning star_value into v_bal;

              insert into public.coin_records
                (family_id, member_id, amount, balance_after, balance_type, category, reason, message, created_by)
              values
                (v_task.family_id, v_member.member_id, -v_award.reward_stars, coalesce(v_bal, 0),
                 'star', 'medal', '勋章重复发放，回收多发奖励：' || v_medal.name,
                 v_medal.name, v_member.member_id);
            end if;

            delete from public.medal_awards where id = v_award.id;

            update public.member_medals
            set count = greatest(count - 1, 0), last_earned_at = now()
            where member_id = v_member.member_id and medal_id = v_medal.id;

            delete from public.member_medals
            where member_id = v_member.member_id and medal_id = v_medal.id and count <= 0;
          end loop;

          -- 单独的回溯流水（无星光扣减时也留痕，金额 0）
          select coalesce(star_value, 0) into v_bal from public.members where id = v_member.member_id;
          insert into public.coin_records
            (family_id, member_id, amount, balance_after, balance_type, category, reason, message, created_by)
          values
            (v_task.family_id, v_member.member_id, 0, coalesce(v_bal, 0),
             'star', 'medal',
             '勋章重复发放，回收多发奖励：' || v_medal.name || ' ×' || v_excess ||
             '（收回特权卡×' || v_cards || '）',
             v_medal.name, v_member.member_id);
        end if;
      end loop;
    end loop;
  end loop;
end;
$$;

notify pgrst, 'reload schema';
