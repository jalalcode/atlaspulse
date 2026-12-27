-- Any failed expectation aborts with an error. Everything is rolled back.
begin;

-- Runs a statement that must fail with a message matching the pattern.
create function pg_temp.must_fail(stmt text, pattern text) returns void language plpgsql as $$
begin
    begin
        execute stmt;
    exception when others then
        if sqlerrm !~ pattern then
            raise exception 'wrong error for [%]: %', stmt, sqlerrm;
        end if;
        return;
    end;
    raise exception 'should have failed: %', stmt;
end $$;

create function pg_temp.must_equal(got bigint, want bigint, label text) returns void language plpgsql as $$
begin
    if got is distinct from want then raise exception '%: got %, want %', label, got, want; end if;
end $$;

insert into auth.users values
    ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002');
insert into public.staff (user_id, display_name) values
    ('00000000-0000-0000-0000-000000000001', 'Editor');

-- n8n (service_role) ------------------------------------------------------
set local role service_role;
insert into public.raw_items (id, url, title)
    values ('10000000-0000-0000-0000-000000000001', 'https://example.com/a', 'A');
insert into public.players (id, slug, name_ar, name_fr)
    values ('20000000-0000-0000-0000-000000000001', 'test-player', 'لاعب', 'Joueur');
insert into public.matches (id, league, season, home_team, away_team, kickoff_at, status) values
    -- Sunday 23:30 UTC was already Monday in Morocco (UTC+1 until 2026-09-20): checks the week boundary.
    ('30000000-0000-0000-0000-000000000001', 'L', 2026, 'X', 'Y', '2026-08-30 23:30+00', 'finished'),
    ('30000000-0000-0000-0000-000000000002', 'L', 2026, 'Y', 'Z', '2026-09-02 20:00+00', 'finished');
insert into public.player_performances (player_id, match_id, team, minutes_played, rating, goals) values
    ('20000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', 'X', 90, 8.0, 2),
    ('20000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000002', 'Y', 0, null, 0);

create temp table ids (name text primary key, id uuid) on commit drop;
grant all on ids to authenticated, anon;
insert into ids select 'report', public.create_draft('{
  "kind":"player_report","category":"players","agent_source":"pipeline",
  "sources":[{"name":"Example","url":"https://example.com/a","raw_item_id":"10000000-0000-0000-0000-000000000001"}],
  "player_ids":["20000000-0000-0000-0000-000000000001"],
  "facts":[{"claim":"x"}],"qa":{"passed":true},
  "translations":{
    "ar":{"slug":"تقرير-اللاعب","title":"ع","lead":"م","body":"ن","seo_title":"س","meta_desc":"و"},
    "fr":{"slug":"rapport-joueur","title":"T","lead":"L","body":"B","seo_title":"S","meta_desc":"M"}}}');
insert into ids select 'politics', public.create_draft('{
  "kind":"news","category":"politics","agent_source":"pipeline",
  "sources":[{"name":"E","url":"https://example.com/p"}],
  "translations":{"ar":{"slug":"p","title":"t","lead":"l","body":"b","seo_title":"s","meta_desc":"m"},"fr":null}}');
insert into ids select 'guide', public.create_draft('{
  "kind":"guide","category":"diaspora","agent_source":"pipeline",
  "sources":[{"name":"E","url":"https://example.com/g"}],
  "translations":{"ar":{"slug":"g","title":"t","lead":"l","body":"b","seo_title":"s","meta_desc":"m"}}}');

select pg_temp.must_equal((select count(*) from public.raw_items where status = 'used'), 1, 'raw item marked used');
select pg_temp.must_fail($$insert into public.raw_items (url, title) values ('https://example.com/a', 'again')$$, 'duplicate key');
select pg_temp.must_fail($$select public.create_draft('{"kind":"news","category":"players","agent_source":"x","translations":{"ar":{}}}')$$, 'sources');
select pg_temp.must_fail($$update public.article_translations set status = 'published'$$, 'signed-in editor');
select pg_temp.must_fail($$insert into public.player_performances (player_id, match_id, team)
    values ('20000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', 'X')$$, 'duplicate key');
select pg_temp.must_equal((select count(*) from public.player_weekly_stats
    where week_start = '2026-08-31' and appearances = 1 and goals = 2 and avg_rating = 8), 1, 'weekly stats');

-- visitor, before publication ----------------------------------------------
set local role anon;
select pg_temp.must_equal((select count(*) from public.article_translations), 0, 'anon sees no drafts');
select pg_temp.must_equal((select count(*) from public.articles), 0, 'anon sees no draft articles');
select pg_temp.must_equal((select count(*) from public.article_sources), 0, 'anon sees no draft sources');
select pg_temp.must_equal((select count(*) from public.players), 1, 'anon sees players');
select pg_temp.must_fail('select * from public.article_qa', 'permission denied');
select pg_temp.must_fail('select * from public.raw_items', 'permission denied');
select pg_temp.must_fail($$select public.create_draft('{}')$$, 'permission denied');
select pg_temp.must_fail('delete from public.players', 'permission denied');

-- signed in, not staff -------------------------------------------------------
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
select pg_temp.must_equal((select count(*) from public.article_translations), 0, 'non-staff sees no drafts');
select pg_temp.must_equal((select count(*) from public.article_qa), 0, 'non-staff sees no QA');
select pg_temp.must_fail($$insert into public.players (slug, name_ar, name_fr) values ('h', 'h', 'h')$$, 'row-level security');
select pg_temp.must_fail($$insert into public.staff (user_id, display_name) values ('00000000-0000-0000-0000-000000000002', 'h')$$, 'permission denied');

-- editor ----------------------------------------------------------------------
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select pg_temp.must_equal((select count(*) from public.article_translations), 4, 'editor sees drafts');
select pg_temp.must_fail($$update public.article_translations set status = 'published'
    where article_id = (select id from ids where name = 'politics')$$, 'not open for publication');
select pg_temp.must_fail($$update public.article_translations set status = 'published'
    where article_id = (select id from ids where name = 'guide')$$, 'last_verified_at');
select pg_temp.must_fail($$update public.article_translations set status = 'published', seo_title = repeat('x', 71)
    where lang = 'fr'$$, 'publishable');
update public.article_translations set status = 'published'
    where lang = 'ar' and article_id = (select id from ids where name = 'report');
select pg_temp.must_equal((select count(*) from public.article_translations
    where reviewed_by = '00000000-0000-0000-0000-000000000001' and published_at is not null), 1, 'review recorded');

-- n8n cannot alter published text --------------------------------------------
set local role service_role;
set local request.jwt.claim.sub = '';
select pg_temp.must_fail($$update public.article_translations set body = 'x' where status = 'published'$$, 'signed-in editor');

-- visitor, after publication: Arabic only, French is still a draft -----------
set local role anon;
select pg_temp.must_equal((select count(*) from public.article_translations), 1, 'anon sees published language only');
select pg_temp.must_equal((select count(*) from public.articles), 1, 'anon sees article');
select pg_temp.must_equal((select count(*) from public.article_sources), 1, 'anon sees sources');

rollback;
\echo 'ALL SCHEMA TESTS PASSED'
