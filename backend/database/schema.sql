-- AtlasPulse: database schema (Supabase / PostgreSQL 15+)
-- Run once on an empty project (SQL Editor or psql). All or nothing: any error rolls back.
--
-- Roles:
--   anon           public website: reads published content only
--   authenticated  signed-in users: extra rights only if listed in `staff`
--   service_role   n8n: bypasses RLS, but cannot publish (see guard_publication)

begin;

-- ---------------------------------------------------------------------------
-- 1. Reference data
-- ---------------------------------------------------------------------------

create table public.categories (
    slug       text primary key,
    name_ar    text not null,
    name_fr    text not null,
    is_active  boolean not null default false   -- inactive: drafts allowed, publishing blocked
);

insert into public.categories (slug, name_ar, name_fr, is_active) values
    ('players',  'اللاعبون المغاربة',   'Joueurs marocains',   true),
    ('diaspora', 'الجالية والفرص',      'Diaspora',            true),
    ('economy',  'الاقتصاد',            'Économie',            false),
    ('tech',     'التكنولوجيا',         'Technologie',         false),
    ('politics', 'السياسة والدبلوماسية', 'Politique',           false);

-- Human editors. Add rows from the SQL Editor after creating the user in Supabase Auth.
create table public.staff (
    user_id       uuid primary key references auth.users (id) on delete restrict,
    display_name  text not null,                -- public byline
    is_active     boolean not null default true,
    created_at    timestamptz not null default now()
);

-- SECURITY DEFINER so policies can call it without recursing into staff's own RLS.
create function public.is_staff() returns boolean
language sql stable security definer set search_path = ''
as $$
    select exists (
        select 1 from public.staff s
        where s.user_id = (select auth.uid()) and s.is_active
    );
$$;

-- ---------------------------------------------------------------------------
-- 2. Ingestion
-- ---------------------------------------------------------------------------

create table public.feeds (
    id               bigint generated always as identity primary key,
    name             text not null,
    url              text not null unique,
    category         text not null references public.categories (slug),
    lang             text not null check (lang in ('ar', 'fr', 'en', 'es', 'it', 'nl')),
    is_official      boolean not null default false,
    is_active        boolean not null default true,
    last_fetched_at  timestamptz
);

-- One story = one real-world event, possibly covered by several outlets.
create table public.stories (
    id          uuid primary key default gen_random_uuid(),
    category    text not null references public.categories (slug),
    headline    text not null,
    created_at  timestamptz not null default now()
);

-- Every fetched item, including rejected ones, so nothing is sent to the LLM twice.
create table public.raw_items (
    id             uuid primary key default gen_random_uuid(),
    feed_id        bigint references public.feeds (id) on delete set null,
    story_id       uuid references public.stories (id) on delete set null,
    url            text not null unique,        -- normalised (no utm_*, no fragment)
    title          text not null,
    summary        text,
    published_at   timestamptz,
    status         text not null default 'new'
                   check (status in ('new', 'grouped', 'used', 'rejected', 'error')),
    status_reason  text,
    fetched_at     timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- 3. Players
-- ---------------------------------------------------------------------------

create table public.players (
    id               uuid primary key default gen_random_uuid(),
    api_football_id  integer unique,
    slug             text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name_ar          text not null,
    name_fr          text not null,
    position         text check (position in ('goalkeeper', 'defender', 'midfielder', 'attacker')),
    current_club     text,
    is_active        boolean not null default true,
    updated_at       timestamptz not null default now()
);

create table public.matches (
    id              uuid primary key default gen_random_uuid(),
    api_fixture_id  integer unique,
    league          text not null,
    season          smallint not null,          -- starting year, e.g. 2026 for 2026/27
    home_team       text not null,
    away_team       text not null,
    kickoff_at      timestamptz not null,
    status          text not null default 'scheduled'
                    check (status in ('scheduled', 'live', 'finished', 'postponed', 'cancelled')),
    home_goals      smallint check (home_goals >= 0),
    away_goals      smallint check (away_goals >= 0),
    updated_at      timestamptz not null default now()
);

create table public.player_performances (
    id              uuid primary key default gen_random_uuid(),
    player_id       uuid not null references public.players (id) on delete cascade,
    match_id        uuid not null references public.matches (id) on delete cascade,
    team            text not null,              -- club at match time, survives transfers
    minutes_played  smallint not null default 0 check (minutes_played between 0 and 150),
    rating          numeric(3,1) check (rating between 0 and 10),   -- null = not rated
    goals           smallint not null default 0 check (goals >= 0),
    assists         smallint not null default 0 check (assists >= 0),
    updated_at      timestamptz not null default now(),
    unique (player_id, match_id)
);

-- ---------------------------------------------------------------------------
-- 4. Editorial content
-- ---------------------------------------------------------------------------

create table public.articles (
    id             uuid primary key default gen_random_uuid(),
    kind           text not null check (kind in ('news', 'player_report', 'guide')),
    category       text not null references public.categories (slug),
    story_id       uuid unique references public.stories (id) on delete set null,
    agent_source   text not null,
    image_url      text,                        -- null = category fallback banner
    image_credit   text,
    image_license  text,
    created_at     timestamptz not null default now(),
    updated_at     timestamptz not null default now(),
    check (image_url is null or (image_credit is not null and image_license is not null))
);

-- One row per language: each has its own slug, review and publication state.
create table public.article_translations (
    id                uuid primary key default gen_random_uuid(),
    article_id        uuid not null references public.articles (id) on delete cascade,
    lang              text not null check (lang in ('ar', 'fr')),
    slug              text not null check (slug <> '' and slug !~ '[[:space:]/?#]'),
    title             text not null,
    lead              text not null,
    body              text not null,            -- Markdown
    seo_title         text,
    meta_desc         text,
    faq               jsonb not null default '[]' check (jsonb_typeof(faq) = 'array'),
    status            text not null default 'draft'
                      check (status in ('draft', 'published', 'rejected', 'archived')),
    last_verified_at  date,                     -- shown on guides
    reviewed_by       uuid references public.staff (user_id) on delete restrict,
    published_at      timestamptz,
    created_at        timestamptz not null default now(),
    updated_at        timestamptz not null default now(),
    unique (article_id, lang),
    unique (lang, slug),
    -- Lengths are enforced at publication, so an overlong draft is kept rather than lost.
    constraint publishable check (
        status <> 'published' or (
            reviewed_by is not null
            and published_at is not null
            and seo_title is not null and char_length(seo_title) between 1 and 70
            and meta_desc is not null and char_length(meta_desc) between 1 and 160
        )
    )
);

create table public.article_sources (
    id           bigint generated always as identity primary key,
    article_id   uuid not null references public.articles (id) on delete cascade,
    raw_item_id  uuid references public.raw_items (id) on delete set null,
    name         text not null,
    url          text not null check (url ~ '^https?://'),
    unique (article_id, url)
);

create table public.article_players (
    article_id  uuid not null references public.articles (id) on delete cascade,
    player_id   uuid not null references public.players (id) on delete cascade,
    primary key (article_id, player_id)
);

-- Internal: extracted facts and the QA agent's verdict. Never public.
create table public.article_qa (
    article_id  uuid primary key references public.articles (id) on delete cascade,
    facts       jsonb not null default '[]',
    report      jsonb not null default '{}',
    created_at  timestamptz not null default now()
);

-- Public corrections log.
create table public.corrections (
    id              bigint generated always as identity primary key,
    translation_id  uuid not null references public.article_translations (id) on delete cascade,
    note            text not null,
    corrected_at    timestamptz not null default now()
);

create table public.automation_logs (
    id           bigint generated always as identity primary key,
    run_id       text,                          -- n8n execution id
    agent_name   text not null,
    step         text,
    status       text not null check (status in ('success', 'error', 'skipped')),
    details      jsonb not null default '{}',
    executed_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- 5. Indexes (beyond those created by primary keys and unique constraints)
-- ---------------------------------------------------------------------------

create index on public.article_translations (lang, published_at desc) where status = 'published';
create index on public.article_translations (created_at) where status = 'draft';
create index on public.articles (category);
create index on public.article_players (player_id);
create index on public.article_sources (raw_item_id);
create index on public.corrections (translation_id);
create index on public.raw_items (fetched_at) where status = 'new';
create index on public.raw_items (story_id);
create index on public.stories (category, created_at desc);
create index on public.matches (kickoff_at);
create index on public.player_performances (match_id);
create index on public.automation_logs (executed_at desc);

-- ---------------------------------------------------------------------------
-- 6. Triggers
-- ---------------------------------------------------------------------------

create function public.touch_updated_at() returns trigger
language plpgsql set search_path = ''
as $$
begin
    new.updated_at := now();
    return new;
end;
$$;

create trigger touch before update on public.players
    for each row execute function public.touch_updated_at();
create trigger touch before update on public.matches
    for each row execute function public.touch_updated_at();
create trigger touch before update on public.player_performances
    for each row execute function public.touch_updated_at();
create trigger touch before update on public.articles
    for each row execute function public.touch_updated_at();
create trigger touch before update on public.article_translations
    for each row execute function public.touch_updated_at();

-- BR-02: only a signed-in editor can publish, or edit text that is already published.
-- Triggers also run for service_role, so this holds even though n8n bypasses RLS.
create function public.guard_publication() returns trigger
language plpgsql set search_path = ''
as $$
declare
    v_kind    text;
    v_active  boolean;
    v_was_published boolean := false;
begin
    if tg_op = 'UPDATE' then
        v_was_published := old.status = 'published';
    end if;

    if new.status <> 'published' and not v_was_published then
        return new;
    end if;

    if not public.is_staff() then
        raise exception 'Only a signed-in editor can publish or change published text';
    end if;

    if new.status = 'published' and not v_was_published then
        select a.kind, c.is_active into v_kind, v_active
        from public.articles a
        join public.categories c on c.slug = a.category
        where a.id = new.article_id;

        if not v_active then
            raise exception 'This category is not open for publication';
        end if;
        if not exists (select 1 from public.article_sources s where s.article_id = new.article_id) then
            raise exception 'An article needs at least one source before publication';
        end if;
        if v_kind = 'guide' and new.last_verified_at is null then
            raise exception 'A guide needs last_verified_at before publication';
        end if;

        new.reviewed_by  := auth.uid();
        new.published_at := coalesce(new.published_at, now());
    end if;

    return new;
end;
$$;

create trigger guard_publication before insert or update on public.article_translations
    for each row execute function public.guard_publication();

-- ---------------------------------------------------------------------------
-- 7. create_draft: stores the unified JSON contract atomically (called by n8n)
-- ---------------------------------------------------------------------------

create function public.create_draft(payload jsonb) returns uuid
language plpgsql set search_path = ''
as $$
declare
    v_id    uuid;
    v_lang  text;
    v_tr    jsonb;
begin
    if jsonb_typeof(payload -> 'sources') is distinct from 'array'
       or jsonb_array_length(payload -> 'sources') = 0 then
        raise exception 'payload.sources must be a non-empty array';
    end if;
    if jsonb_typeof(payload #> '{translations,ar}') is distinct from 'object' then
        raise exception 'payload.translations.ar is required';
    end if;

    insert into public.articles
        (kind, category, story_id, agent_source, image_url, image_credit, image_license)
    values (
        payload ->> 'kind',
        payload ->> 'category',
        (payload ->> 'story_id')::uuid,
        payload ->> 'agent_source',
        payload #>> '{image,url}',
        payload #>> '{image,credit}',
        payload #>> '{image,license}'
    )
    returning id into v_id;

    for v_lang, v_tr in select key, value from jsonb_each(payload -> 'translations') loop
        continue when jsonb_typeof(v_tr) = 'null';
        insert into public.article_translations
            (article_id, lang, slug, title, lead, body, seo_title, meta_desc, faq)
        values (
            v_id, v_lang, v_tr ->> 'slug', v_tr ->> 'title', v_tr ->> 'lead', v_tr ->> 'body',
            v_tr ->> 'seo_title', v_tr ->> 'meta_desc', coalesce(v_tr -> 'faq', '[]'::jsonb)
        );
    end loop;

    insert into public.article_sources (article_id, raw_item_id, name, url)
    select v_id, (s ->> 'raw_item_id')::uuid, s ->> 'name', s ->> 'url'
    from jsonb_array_elements(payload -> 'sources') s;

    insert into public.article_players (article_id, player_id)
    select v_id, p::uuid
    from jsonb_array_elements_text(coalesce(payload -> 'player_ids', '[]'::jsonb)) p;

    insert into public.article_qa (article_id, facts, report)
    values (v_id, coalesce(payload -> 'facts', '[]'::jsonb), coalesce(payload -> 'qa', '{}'::jsonb));

    update public.raw_items set status = 'used'
    where id in (select raw_item_id from public.article_sources where article_id = v_id);

    return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- 8. Weekly player ranking (weeks start Monday, Morocco time)
-- ---------------------------------------------------------------------------

create view public.player_weekly_stats with (security_invoker = true) as
select
    date_trunc('week', m.kickoff_at at time zone 'Africa/Casablanca')::date as week_start,
    p.id as player_id,
    p.slug,
    p.name_ar,
    p.name_fr,
    count(*) filter (where pp.minutes_played > 0) as appearances,
    sum(pp.minutes_played) as minutes_played,
    sum(pp.goals)          as goals,
    sum(pp.assists)        as assists,
    round(avg(pp.rating), 2) as avg_rating
from public.player_performances pp
join public.players p on p.id = pp.player_id
join public.matches m on m.id = pp.match_id
where m.status = 'finished'
group by 1, 2, 3, 4, 5;

-- ---------------------------------------------------------------------------
-- 9. Privileges and Row Level Security
-- ---------------------------------------------------------------------------

-- Start from nothing, then grant explicitly (does not rely on Supabase defaults).
revoke all on all tables in schema public from anon, authenticated;
revoke execute on function public.create_draft(jsonb) from public, anon, authenticated;

grant usage on schema public to anon, authenticated, service_role;
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to authenticated, service_role;
grant execute on function public.create_draft(jsonb) to service_role;
grant execute on function public.is_staff() to anon, authenticated, service_role;

grant select on
    public.categories, public.staff, public.players, public.matches,
    public.player_performances, public.player_weekly_stats, public.articles,
    public.article_translations, public.article_sources, public.article_players,
    public.corrections
to anon, authenticated;

grant select on
    public.feeds, public.stories, public.raw_items, public.article_qa, public.automation_logs
to authenticated;

grant insert, update, delete on
    public.feeds, public.stories, public.raw_items, public.players, public.matches,
    public.player_performances, public.articles, public.article_translations,
    public.article_sources, public.article_players, public.corrections
to authenticated;

alter table public.categories           enable row level security;
alter table public.staff                enable row level security;
alter table public.feeds                enable row level security;
alter table public.stories              enable row level security;
alter table public.raw_items            enable row level security;
alter table public.players              enable row level security;
alter table public.matches              enable row level security;
alter table public.player_performances  enable row level security;
alter table public.articles             enable row level security;
alter table public.article_translations enable row level security;
alter table public.article_sources      enable row level security;
alter table public.article_players      enable row level security;
alter table public.article_qa           enable row level security;
alter table public.corrections          enable row level security;
alter table public.automation_logs      enable row level security;

-- Public reads
create policy public_read on public.categories          for select using (true);
create policy public_read on public.staff               for select using (true);
create policy public_read on public.players             for select using (true);
create policy public_read on public.matches             for select using (true);
create policy public_read on public.player_performances for select using (true);

create policy public_read on public.article_translations
    for select using (status = 'published');
create policy public_read on public.articles
    for select using (exists (
        select 1 from public.article_translations t
        where t.article_id = articles.id and t.status = 'published'));
create policy public_read on public.article_sources
    for select using (exists (
        select 1 from public.article_translations t
        where t.article_id = article_sources.article_id and t.status = 'published'));
create policy public_read on public.article_players
    for select using (exists (
        select 1 from public.article_translations t
        where t.article_id = article_players.article_id and t.status = 'published'));
create policy public_read on public.corrections
    for select using (exists (
        select 1 from public.article_translations t
        where t.id = corrections.translation_id and t.status = 'published'));

-- Editors
create policy staff_read on public.article_qa      for select to authenticated using ((select public.is_staff()));
create policy staff_read on public.automation_logs for select to authenticated using ((select public.is_staff()));

create policy staff_all on public.feeds                for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.stories              for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.raw_items            for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.players              for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.matches              for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.player_performances  for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.articles             for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.article_translations for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.article_sources      for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.article_players      for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));
create policy staff_all on public.corrections          for all to authenticated using ((select public.is_staff())) with check ((select public.is_staff()));

commit;
