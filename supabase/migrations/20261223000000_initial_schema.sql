-- Access remains closed until trusted Slack workspace verification is implemented.
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create type public.lunch_status as enum ('draft', 'open', 'closed', 'cancelled');
create type private.notification_status as enum ('pending', 'queued', 'sent', 'failed', 'unknown');

create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  slack_user_id text not null check (length(trim(slack_user_id)) > 0),
  workspace_id text not null check (length(trim(workspace_id)) > 0),
  display_name text not null check (length(trim(display_name)) > 0),
  unique (workspace_id, slack_user_id),
  unique (id, workspace_id)
);

create table public.restaurants (
  id uuid primary key default gen_random_uuid(),
  workspace_id text not null,
  name text not null check (length(trim(name)) between 1 and 200),
  url text not null check (url ~* '^https?://[^[:space:]/?#]+([^[:space:]]*)?$'),
  created_by uuid not null,
  created_at timestamptz not null default now(),
  foreign key (created_by, workspace_id) references public.profiles (id, workspace_id),
  unique (id, workspace_id)
);

create table public.lunch_events (
  id uuid primary key default gen_random_uuid(),
  workspace_id text not null,
  organizer_id uuid not null,
  departure_at timestamptz not null,
  deadline_at timestamptz not null,
  status public.lunch_status not null default 'draft',
  selected_candidate_id uuid,
  created_at timestamptz not null default now(),
  published_at timestamptz,
  check (deadline_at <= departure_at),
  check ((status = 'closed') = (selected_candidate_id is not null)),
  foreign key (organizer_id, workspace_id) references public.profiles (id, workspace_id),
  unique (id, workspace_id)
);

create table public.lunch_candidates (
  id uuid primary key default gen_random_uuid(),
  lunch_event_id uuid not null,
  restaurant_id uuid not null,
  workspace_id text not null,
  foreign key (lunch_event_id, workspace_id) references public.lunch_events (id, workspace_id) on delete cascade,
  foreign key (restaurant_id, workspace_id) references public.restaurants (id, workspace_id),
  unique (lunch_event_id, restaurant_id),
  unique (id, lunch_event_id),
  unique (id, workspace_id)
);

alter table public.lunch_events add constraint selected_candidate_belongs_to_event
  foreign key (selected_candidate_id, id) references public.lunch_candidates (id, lunch_event_id);

create table public.lunch_votes (
  candidate_id uuid not null,
  user_id uuid not null,
  workspace_id text not null,
  created_at timestamptz not null default now(),
  primary key (candidate_id, user_id),
  foreign key (candidate_id, workspace_id) references public.lunch_candidates (id, workspace_id) on delete cascade,
  foreign key (user_id, workspace_id) references public.profiles (id, workspace_id)
);

create table private.slack_notifications (
  id uuid primary key default gen_random_uuid(),
  lunch_event_id uuid not null unique references public.lunch_events (id) on delete cascade,
  request_id bigint,
  status private.notification_status not null default 'pending',
  attempts integer not null default 0 check (attempts >= 0),
  last_error text,
  created_at timestamptz not null default now()
);

create index restaurants_workspace_idx on public.restaurants (workspace_id);
create index lunch_events_workspace_created_idx on public.lunch_events (workspace_id, created_at desc);
create index lunch_events_organizer_created_idx on public.lunch_events (organizer_id, created_at desc);
create index lunch_candidates_event_idx on public.lunch_candidates (lunch_event_id);
create index lunch_votes_user_idx on public.lunch_votes (user_id);

alter table public.profiles enable row level security;
alter table public.restaurants enable row level security;
alter table public.lunch_events enable row level security;
alter table public.lunch_candidates enable row level security;
alter table public.lunch_votes enable row level security;
-- No policies: both reads and writes are denied for API roles until identity is verified.
revoke all on public.profiles, public.restaurants, public.lunch_events, public.lunch_candidates, public.lunch_votes from anon, authenticated;
revoke all on all tables in schema private from public, anon, authenticated;
