-- =============================================================================
-- Storage: owners can read (list) objects under their own prefix in every
-- platform bucket. Without a SELECT policy, UPDATE/DELETE/upsert through the
-- Storage API match zero rows, because Postgres applies SELECT policies to the
-- rows an UPDATE or DELETE reads.
-- =============================================================================
do $$
begin
  if to_regclass('storage.objects') is null then
    raise notice 'storage schema not found: skipping';
    return;
  end if;
  execute $p$
    create policy "platform: owners read own prefix" on storage.objects for select to authenticated
      using (bucket_id in ('avatars','space-media','documents','verification')
             and (storage.foldername(name))[1] = (select auth.uid())::text)
  $p$;
end $$;
