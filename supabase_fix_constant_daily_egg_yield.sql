-- ==============================================================================
-- AL REHMAN META EGGS — CONSTANT DAILY EGG YIELD & ANTI-DOUBLE-HARVEST FIX
-- Run ONCE in Supabase Dashboard -> SQL Editor -> Run
--
-- Guarantees:
--   1. Every active Hen strictly yields 1 Egg / 24h CONSTANTLY:
--      1 Hen = 1 Egg/day | 2 Hens = 2 Eggs/day | 3 Hens = 3 Eggs/day | 10 Hens = 10 Eggs/day
--   2. Atomic row-locked RPC `claim_daily_harvest` prevents multi-tab / reload
--      race conditions (impossible to receive 1 today and 2 or 3 tomorrow for the same hen).
--   3. Trigger protection blocks stale/cached client tabs & blocked accounts from
--      double-harvesting within 24 hours and eliminates double referral egg rewards.
-- ==============================================================================

-- 1. Ensure required columns & clean defaults
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS last_harvest_at TIMESTAMPTZ DEFAULT NULL;
ALTER TABLE public.users ALTER COLUMN egg_vault SET DEFAULT 0;
ALTER TABLE public.farm_assets ADD COLUMN IF NOT EXISTS last_harvest_at TIMESTAMPTZ DEFAULT NULL;
ALTER TABLE public.farm_assets ADD COLUMN IF NOT EXISTS daily_yield_per_unit INT NOT NULL DEFAULT 1;

-- 2. Normalize existing database records to strictly 1 Egg/day per Hen
UPDATE public.users
SET egg_vault = 0
WHERE egg_vault IS NULL OR egg_vault < 0;

UPDATE public.platform_settings
SET daily_egg_yield = 1,
    contract_duration_days = COALESCE(contract_duration_days, 120),
    updated_at = NOW()
WHERE id = 1;

UPDATE public.farm_assets
SET daily_yield_per_unit = 1,
    term_days = 120,
    total_return_eggs = units * 120,
    last_harvest_at = COALESCE(last_harvest_at, purchased_at)
WHERE daily_yield_per_unit IS DISTINCT FROM 1
   OR term_days IS DISTINCT FROM 120
   OR total_return_eggs IS DISTINCT FROM (units * 120)
   OR last_harvest_at IS NULL;

-- Mark expired hen contracts as completed so they stop yielding after 120 days
UPDATE public.farm_assets
SET status = 'completed'
WHERE status = 'active' AND expires_at <= NOW();

-- 3. Enforce constant rate (1 Egg/day per Hen) on all future inserts & updates to farm_assets
CREATE OR REPLACE FUNCTION public.enforce_constant_hen_contract()
RETURNS TRIGGER AS $$
BEGIN
  NEW.daily_yield_per_unit := 1;
  NEW.term_days := COALESCE(NEW.term_days, 120);
  NEW.total_return_eggs := GREATEST(1, COALESCE(NEW.units, 1)) * NEW.term_days;

  IF TG_OP = 'INSERT' THEN
    IF NEW.last_harvest_at IS NULL THEN
      NEW.last_harvest_at := COALESCE(NEW.purchased_at, NOW());
    END IF;
  ELSIF TG_OP = 'UPDATE' THEN
    -- Prevent stale client tabs from re-harvesting the same batch within 24h
    IF current_setting('app.harvest_rpc', true) IS DISTINCT FROM '1'
       AND NEW.last_harvest_at IS DISTINCT FROM OLD.last_harvest_at
       AND OLD.last_harvest_at IS NOT NULL
       AND NOW() < (OLD.last_harvest_at + INTERVAL '23 hours 55 minutes') THEN
      NEW.last_harvest_at := OLD.last_harvest_at;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_enforce_constant_hen_contract ON public.farm_assets;
CREATE TRIGGER trg_enforce_constant_hen_contract
BEFORE INSERT OR UPDATE ON public.farm_assets
FOR EACH ROW
EXECUTE FUNCTION public.enforce_constant_hen_contract();

-- 4. Guard users table against stale cached browser tabs double-crediting harvest eggs
CREATE OR REPLACE FUNCTION public.guard_user_harvest_update()
RETURNS TRIGGER AS $$
DECLARE
  v_active_hens INT := 0;
  v_asset_count INT := 0;
BEGIN
  -- Bypass guard when executing inside verified atomic RPC or normal Admin Panel edits (which don't alter last_harvest_at)
  IF current_setting('app.harvest_rpc', true) = '1'
     OR NEW.last_harvest_at IS NOT DISTINCT FROM OLD.last_harvest_at THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(SUM(units), 0), COUNT(*)
  INTO v_active_hens, v_asset_count
  FROM public.farm_assets
  WHERE LOWER(username) = LOWER(OLD.username)
    AND status = 'active'
    AND expires_at > NOW();

  -- Reject harvest inflation for Blocked accounts or 0-hen accounts, or repeat harvest within 24h for single-batch owners
  IF OLD.status = 'Blocked'
     OR v_active_hens <= 0
     OR (v_asset_count <= 1 AND OLD.last_harvest_at IS NOT NULL AND NOW() < (OLD.last_harvest_at + INTERVAL '23 hours 55 minutes')) THEN
    NEW.egg_vault := OLD.egg_vault;
    NEW.last_harvest_at := OLD.last_harvest_at;
    RETURN NEW;
  END IF;

  -- Clamp maximum single harvest increase strictly to total owned active hens (1 Egg/Hen)
  IF COALESCE(NEW.egg_vault, 0) > COALESCE(OLD.egg_vault, 0) + v_active_hens THEN
    NEW.egg_vault := COALESCE(OLD.egg_vault, 0) + v_active_hens;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_guard_user_harvest_update ON public.users;
CREATE TRIGGER trg_guard_user_harvest_update
BEFORE UPDATE ON public.users
FOR EACH ROW
EXECUTE FUNCTION public.guard_user_harvest_update();

-- 5. Atomic Row-Locked RPC for Daily 24h Harvest (Strict 1 Egg/Hen/24h Constant)
CREATE OR REPLACE FUNCTION public.claim_daily_harvest(
  p_username TEXT,
  p_asset_id BIGINT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user RECORD;
  v_asset RECORD;
  v_now TIMESTAMPTZ := NOW();
  v_anchor TIMESTAMPTZ;
  v_ready_units INT := 0;
  v_ready_eggs INT := 0;
  v_asset_ids BIGINT[] := ARRAY[]::BIGINT[];
  v_nearest_next TIMESTAMPTZ := NULL;
  v_new_vault INT := 0;
BEGIN
  IF p_username IS NULL OR TRIM(p_username) = '' THEN
    RETURN jsonb_build_object(
      'success', FALSE,
      'eggs_collected', 0,
      'message', 'Invalid username.'
    );
  END IF;

  PERFORM set_config('app.harvest_rpc', '1', TRUE);

  -- Lock user row so concurrent tabs/devices wait and cannot double-collect
  SELECT id, username, status, COALESCE(egg_vault, 0) AS egg_vault
  INTO v_user
  FROM public.users
  WHERE LOWER(username) = LOWER(TRIM(p_username))
  ORDER BY id ASC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', FALSE,
      'eggs_collected', 0,
      'message', 'Farmer account not found.'
    );
  END IF;

  IF v_user.status = 'Blocked' THEN
    RETURN jsonb_build_object(
      'success', FALSE,
      'eggs_collected', 0,
      'egg_vault', v_user.egg_vault,
      'message', 'Account is blocked. Please contact customer support.'
    );
  END IF;

  -- Lock active, non-expired hen contracts owned by this farmer
  FOR v_asset IN
    SELECT id, units, purchased_at, last_harvest_at, expires_at
    FROM public.farm_assets
    WHERE LOWER(username) = LOWER(v_user.username)
      AND status = 'active'
      AND expires_at > v_now
      AND (p_asset_id IS NULL OR id = p_asset_id)
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    v_anchor := COALESCE(v_asset.last_harvest_at, v_asset.purchased_at, v_now);

    IF (v_anchor + INTERVAL '24 hours') <= v_now THEN
      v_ready_units := v_ready_units + GREATEST(1, COALESCE(v_asset.units, 1));
      -- Strictly constant: 1 Hen = 1 Egg per 24h cycle (1->1, 2->2, 3->3, 10->10)
      v_ready_eggs := v_ready_eggs + GREATEST(1, COALESCE(v_asset.units, 1));
      v_asset_ids := array_append(v_asset_ids, v_asset.id);
    ELSE
      IF v_nearest_next IS NULL OR (v_anchor + INTERVAL '24 hours') < v_nearest_next THEN
        v_nearest_next := v_anchor + INTERVAL '24 hours';
      END IF;
    END IF;
  END LOOP;

  -- Close expired contracts
  UPDATE public.farm_assets
  SET status = 'completed'
  WHERE LOWER(username) = LOWER(v_user.username)
    AND status = 'active'
    AND expires_at <= v_now;

  IF v_ready_eggs = 0 THEN
    RETURN jsonb_build_object(
      'success', FALSE,
      'eggs_collected', 0,
      'egg_vault', v_user.egg_vault,
      'next_unlock_time', v_nearest_next,
      'message', CASE
        WHEN v_nearest_next IS NOT NULL THEN 'Harvest cooldown active. Next egg ready after 24h.'
        ELSE 'No active hen units available in your coop to produce eggs.'
      END
    );
  END IF;

  UPDATE public.farm_assets
  SET last_harvest_at = v_now,
      daily_yield_per_unit = 1
  WHERE id = ANY(v_asset_ids);

  UPDATE public.users
  SET egg_vault = COALESCE(egg_vault, 0) + v_ready_eggs,
      last_harvest_at = v_now,
      updated_at = v_now
  WHERE id = v_user.id
  RETURNING egg_vault INTO v_new_vault;

  INSERT INTO public.harvest_logs (username, active_units, eggs_collected, harvested_at, next_harvest_at)
  VALUES (v_user.username, v_ready_units, v_ready_eggs, v_now, v_now + INTERVAL '24 hours');

  RETURN jsonb_build_object(
    'success', TRUE,
    'eggs_collected', v_ready_eggs,
    'active_units', v_ready_units,
    'egg_vault', v_new_vault,
    'harvested_at', v_now,
    'harvested_asset_ids', to_jsonb(v_asset_ids),
    'message', 'Harvested ' || v_ready_eggs || ' fresh egg(s) (Strictly 1 Egg per Hen/24h).'
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.claim_daily_harvest(TEXT, BIGINT) TO anon, authenticated, service_role;

-- 6. Prevent double referral egg rewards (Frontend already credits +1 Egg/Hen on purchase/approval)
DROP TRIGGER IF EXISTS trg_reward_upliner_on_farm_asset ON public.farm_assets;

-- 7. Reload PostgREST schema cache so the new RPC endpoint is available immediately
NOTIFY pgrst, 'reload schema';

-- Verification Check: Confirm all active assets are locked to 1 Egg/day per Hen
SELECT id, username, units, daily_yield_per_unit, status, last_harvest_at, expires_at
FROM public.farm_assets
WHERE status = 'active'
ORDER BY id DESC;
