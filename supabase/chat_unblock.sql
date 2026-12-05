-- Chat unblock + block sample text (additive).
-- Run after supabase/app_rpcs_v103.sql. Idempotent. Do not run from the app.
-- chat_blocks stays RPC-only (no new table policies).

ALTER TABLE public.chat_blocks
  ADD COLUMN IF NOT EXISTS id uuid NOT NULL DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS sample_text text;

CREATE UNIQUE INDEX IF NOT EXISTS chat_blocks_id_key ON public.chat_blocks (id);

CREATE OR REPLACE FUNCTION public.block_author(
  p_blocker_id text,
  p_post_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  target_author text;
  post_body text;
BEGIN
  IF p_blocker_id IS NULL OR length(trim(p_blocker_id)) = 0 THEN
    RAISE EXCEPTION 'blocker_id required';
  END IF;

  SELECT author_id, body
    INTO target_author, post_body
  FROM public.chat_posts
  WHERE id = p_post_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post not found';
  END IF;

  IF target_author = p_blocker_id THEN
    RAISE EXCEPTION 'Cannot block yourself';
  END IF;

  INSERT INTO public.chat_blocks (blocker_id, blocked_author_id, sample_text)
  VALUES (
    p_blocker_id,
    target_author,
    left(post_body, 80)
  )
  ON CONFLICT (blocker_id, blocked_author_id) DO NOTHING;
END;
$$;

REVOKE ALL ON FUNCTION public.block_author(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.block_author(text, uuid) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.list_my_blocks(
  p_viewer_id text
)
RETURNS TABLE (
  block_id uuid,
  sample_text text,
  created_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    b.id AS block_id,
    b.sample_text,
    b.created_at
  FROM public.chat_blocks b
  WHERE b.blocker_id = p_viewer_id
  ORDER BY b.created_at DESC
  LIMIT 200;
$$;

REVOKE ALL ON FUNCTION public.list_my_blocks(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.list_my_blocks(text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.unblock_author(
  p_viewer_id text,
  p_block_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  DELETE FROM public.chat_blocks
  WHERE id = p_block_id
    AND blocker_id = p_viewer_id;
END;
$$;

REVOKE ALL ON FUNCTION public.unblock_author(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.unblock_author(text, uuid) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
