# Changelog

## 0.6.18

### Added

- **`current_user` knows its roles.**

  ```ruby
  current_user.roles                 # [:admin, :fulfillment]
  current_user.role?(:admin)
  current_user.can?(:ship, :orders)
  ```

  They are the controller's answers (`current_roles`, `current_ability`), so they follow
  the ability file and an app's `current_roles` override, and they are read on first
  use. Nothing is saved on the user: a record loaded outside a request (`User.find`, a
  job) has no roles and a `can?` that is false, as does any user in an app with no
  ability file. A model that already defines `roles`, `role?`, `can?`, `cannot?` or
  `ability` keeps its own.

### Changed

- **An app with no user model now has a `current_user`.** It used to be nil. It is now
  a `Belt::Authentication::TokenUser`: the person on the token (`id`, `email`, `name`,
  `username`, `admin?`, `email_verified?`, and the roles above), saved nowhere. So
  `user_signed_in?` is true and `authenticate_user!` passes for a signed-in caller
  there, where both used to say nobody. The same goes for an app whose `User` class
  isn't `cognito_authenticatable`. Still nil for an anonymous request, a token with no
  `sub`, and `skip_cognito_identity?`. Apps with a `cognito_authenticatable` model get
  the record, as before.

## 0.6.17

### Added

- **`Belt::Ability`: who may do what, in one file.** A CanCan-shaped policy for an app
  whose roles are Cognito groups:

  ```ruby
  class Ability < Belt::Ability
    role :admin, group: :admins do
      can :manage, :all
    end

    role :fulfillment do
      can %i[index show ship buy_label], :orders
    end

    signed_in { can :session, :users }   # any signed-in person, role or not
    anyone    { can :create, :webhooks } # no sign-in
  end
  ```

  `authorize_with Ability` in `ApplicationController` checks every action of every
  controller under it before it runs: **401** signed out, **403** not allowed. An
  action nothing lists is refused, so a new route is closed until someone opens it.
  A person in several groups may do what any one of their roles may.
  - Controllers get `can?(:ship, :orders)`, `authorize!`, `current_roles` and
    `current_ability`. `current_ability.as_json` is the roles, their label and what
    they add up to, for a frontend to ask the same list the API enforces.
  - `skip_authorization only: [...]` leaves actions unchecked, and `ability_resource
    :name` changes what a controller is called in the file.
  - `Belt::Authentication::NotAuthorized` carries `action`, `resource` and `roles`.

  Nothing changes for an app without `authorize_with`. `require_cognito_group` stays
  for a controller or two; the record's mirrored `role` is untouched.

## 0.6.16

### Added

- **`belt auth grant`, `revoke` and `list`.** Who is in which Cognito group of an
  environment's pool, without reaching for `aws cognito-idp`:
  - `belt auth grant sam@example.com fulfillment -e dev` adds them to the groups
    named and leaves their other groups alone, so a person can hold several.
  - `belt auth revoke sam@example.com admins -e dev` removes only the groups named,
    and warns when that leaves a group with nobody in it.
  - `belt auth list -e dev` prints every user with their status and groups.
  The environment is required (`-e` or `BELT_ENV`). The pool comes from the
  environment's terraform output (the parent's for a nested environment); `--pool NAME`
  picks one of several and `--pool-id` skips the lookup. An email is resolved to the
  pool's username; an unknown user or group stops before anything changes.
  `belt g auth --groups` now prints this instead of the raw `aws` line.

### Security

- **`Belt::Inflector.underscore` no longer uses a backtracking regex** (CodeQL
  `rb/polynomial-redos`, code scanning alert #16). The two `gsub` passes are now one
  lookaround pattern that matches in linear time. Output is unchanged.

## 0.6.15

### Added

- **Roles by Cognito group.** For an app whose roles are just "which group is this
  person in", with no user table:
  - `belt g auth --groups admins,fulfillment` writes an `aws_cognito_user_group` per
    name (per pool) into `cognito.tf`. Terraform makes the groups; who is in them is
    managed outside Terraform.
  - Controllers get `require_cognito_group :admins, :fulfillment` (a class-level
    guard that takes `only:`/`except:`), `require_cognito_group!(*groups)` for your own
    `before_action`, and `cognito_group?(*groups)`.
  - `Belt::Authentication::NotAuthorized` maps to **403**, next to
    `NotAuthenticated`'s 401. A signed-out caller still gets 401.
  Nothing changes for an app that doesn't use them. See `belt explain authentication`.

## 0.6.14

### Fixed

- **Two `belt deploy frontend` runs at once no longer wreck each other.** The
  build runs in place, so dev and prod deploying from one checkout shared
  `node_modules/` and `dist/`, and prod could upload dev's build. Two deploys to
  the same env interleaved their S3 syncs, and one run's `--delete` removed the
  other's bundle, which left a blank page (`index.html` pointing at a missing
  JS file). A second deploy now waits, printing `⏳ … waiting for it...`, on a
  per-checkout lock and a per-app/env/frontend lock. These are `flock`s in the
  system temp dir, and the OS releases them when the process exits.
- Frontend deploys upload new assets first, then the HTML, and only then delete
  old assets. Previously the old assets were deleted before the new
  `index.html` went up, so the live page briefly pointed at a missing bundle.

## 0.6.13

### Added

- **A model can choose a GSI's projection.** An `indexes(...)` entry takes
  `projection: :keys_only` or `projection: { include: %w[warnTurn] }`, and
  `belt setup tables` writes `projection_type = "KEYS_ONLY"` / `"INCLUDE"` (with
  `non_key_attributes`) instead of always `"ALL"`. `belt generate index` takes
  `--projection keys_only|all|include:a,b`. `ALL` stays the default, so existing
  apps regenerate the same file. A narrower index stops every write to a row from
  rewriting its full copy in the index; queries on it return only the projected
  attributes, so read the rest with `find`. A projection the generator can't read
  aborts instead of falling back to `ALL`, and a regen that would turn a
  hand-set `KEYS_ONLY`/`INCLUDE` back into `ALL` is treated like a dropped GSI
  (prompt, or skip on generator sync). See `belt explain models`.

### Added

- **`throttle:` cascades in routes.rb.** `gateway :api, throttle: { rate:, burst: }`
  sets a default for every route; `scope`, `namespace`, `function` and
  `resources` blocks pass theirs down to the routes inside (nested resources,
  `member` / `collection` included). The nearest one wins, and `throttle: false`
  on a route or block opts out. A bad value now fails on the line that declares
  it. A gateway default is a route-level throttle, so it wins over
  `config/lambda/<fn>.yml` `throttle:` and the provider's stage `throttle`.
  (Fizzy #2010)
- `belt explain routing` has a Throttling section. It explains that API Gateway
  limits are per route, not per caller, and includes a WAF rate-based-rule recipe
  (REGIONAL web ACL, scoped down to the routes that cost money, attached through
  conveyor-belt's `waf_web_acl_arn`) for per-IP limits. `belt explain throttle`,
  `rate_limit` and `waf` open it.

### Security

- **A deployed stack no longer puts exception details in error responses.** A
  500 from a stack whose `ENVIRONMENT` started with `dev` carried the exception
  class, message and backtrace in the body. A deployed dev stack is as public as
  prod, and that output hands a stranger file paths, gem versions and internal
  messages. Inside Lambda the details now stay in the logs (`belt logs`) unless
  the function sets `BELT_VERBOSE_ERRORS=true`. Outside Lambda (`belt server`,
  specs) nothing changes: `dev*`, `local` and `test` are still verbose.
  `BELT_VERBOSE_ERRORS=false` turns the details off everywhere. See UPGRADING.md.

### Fixed

- **A prod deploy with a custom domain now actually makes the domain resolve.**
  The apex sync copies the apex, `www` and `api` alias records into the root zone
  using the env's `cloudfront_domain_name` and `api_gateway_*` outputs, but the
  generated environment `outputs.tf` never forwarded them from `module.app`. The
  sync skipped the records without a word and still printed "Apex DNS synced",
  leaving a deployed site at NXDOMAIN. New environments get the outputs, and a
  missing output is now a warning naming the domain. Existing projects: add the
  four outputs from `lib/templates/environment/outputs.tf.erb` to each env's
  `outputs.tf` and run `belt deploy prod`.

- **The first prod deploy with a custom domain no longer hangs on certificate
  validation.** Prod uses the apex domain, so ACM can only see the validation
  CNAME in the root zone. Terraform writes it to the prod zone, and belt copied
  it to the root zone only after `terraform apply` finished. The apply was
  waiting on that record, so it ran out its 75-minute timeout and aborted.
  The rerun hit the same wait. `belt deploy prod` now polls ACM during the apply
  and publishes the CNAME to the root zone as soon as ACM issues it.
- **`belt dns sync-validation prod` finds the certificate in apps without a
  `certificate_arn` output.** It read only that output, which the app template
  doesn't define and which is empty until a first apply finishes. It now falls
  back to asking ACM for pending certs on the domain.

## 0.6.12

### Security

- **An unsigned `Authorization: Bearer` token is no longer believed.** On a route
  without an API Gateway authorizer, `Belt::Authentication::Claims.from_event`
  base64-decoded the header token and returned its payload as the caller's
  claims with no signature check, so a made-up token naming any `sub` and the
  admin group made `current_user`, `cognito_admin?` and `authenticate_user!`
  treat the caller as that user (and wrote the forged email, name and role to
  their row). Header tokens are now verified by
  `Belt::Authentication::TokenVerifier`: RS256 only, key by `kid` from the pool's
  JWKS (cached per container), and `exp`, `iss`, `token_use == 'id'` and `aud`
  all required. A token that can't be verified, including when no pool or
  client id is configured, yields no claims. Routes behind `auth: :cognito`
  were not affected and are unchanged. (Fizzy #2002)

### Added

- `config.authentication.client_ids` (default: `COGNITO_CLIENT_ID`,
  comma-separated): the app client ids a header token may be issued for.

### Changed

- Apps that read `current_user` on a route with no authorizer must set
  `COGNITO_USER_POOL_ID` and `COGNITO_CLIENT_ID` on the Lambda, or those
  requests become anonymous. See UPGRADING.md.
- `Claims.decode` is unchanged (payload parsing, no signature check) but is no
  longer used to establish identity.

## 0.6.11

### Added

- **Frontends answer HTTP 404 for an address that doesn't exist.** A single-page
  app on S3 + CloudFront answered every path with `index.html` and 200, so
  crawlers and agents couldn't tell a missing page from a real one. For a
  frontend with `src/seo.js`, the prerender step now writes `404.html` (the app's
  own "not found" route, `noindex`) and `.belt-routes.json`: the public pages plus
  the app's routes, read from its `<Route path="/...">` declarations and
  `seo.privatePaths`, so there is no second route list to keep in sync.
  `belt deploy frontend` publishes the routes to a CloudFront KeyValueStore, and
  a router function on the distribution serves pages from their prerendered
  files, app routes from `index.html`, and anything else from `404.html` with
  status 404. It fails open: before routes are published, or if the store can't
  be read, every path behaves as before. Generated `frontend.tf` includes the
  store and function; existing apps opt in via UPGRADING.md. (Fizzy #1985)
- A frontend whose own build prerenders its pages gets real 404s too: belt
  leaves the pages alone and adds the app routes (and `404.html` if the build
  wrote none). The build can write `.belt-routes.json` with `pages` and
  `objects` to say where its pages are stored.
- `llms-full.txt` is uploaded `no-cache`, like `llms.txt`.
- **`belt frontend router`** writes or refreshes
  `infrastructure/modules/app/belt_frontend_router.js`.
- The React template has a `NotFound` page on `<Route path="*">`.

## 0.6.10

### Changed

- **SEO prerender is a belt deploy step, not app code.** `belt deploy frontend`
  now prerenders any frontend with a `src/seo.js` manifest after `npm run build`:
  it builds `src/entry-server.*` with `vite build --ssr` (when present) and writes
  per-page HTML (title, description, canonical, Open Graph, JSON-LD),
  `robots.txt`, `sitemap.xml` and `llms.txt` into the build output, so the
  `--delete` sync reproduces them on every deploy. The script ships in the gem
  (`lib/belt/frontend/prerender.mjs`), so existing apps opt in with just a
  manifest instead of copying `scripts/prerender.js`. New React frontends build
  with plain `vite build`. Frontends whose build already prerenders (0.6.6–0.6.9
  templates) are detected and skipped; frontends without `src/seo.js` deploy as
  before. (Fizzy #1930)

### Added

- **`belt frontend prerender [--frontend NAME]`** builds a frontend and runs the
  SEO prerender locally.
- **`public/robots.txt` overrides the generated robots.txt** in indexable
  environments. Non-indexable environments still get `Disallow: /`.

## 0.6.9

### Fixed

- **`belt deploy` no longer hangs forever on an interactive terraform prompt.**
  `run_terraform_plan` shelled out to `terraform plan` via `Open3.popen3` with
  no `-input=false` and left the child's stdin open. If terraform ever hit a
  prompt (a missing variable, a backend/provider confirmation), it blocked on
  `read()` from a pipe nobody was feeding — an unattended `belt deploy --auto`
  could sit at 0% CPU indefinitely (observed: ~8 hours). The plan now runs with
  `-input=false`, sets `TF_IN_AUTOMATION=1`, and closes the child's stdin so
  terraform gets EOF instead of blocking. `terraform init`, the ACM-bootstrap
  `terraform apply`, the final `terraform apply`, and the automated
  `terraform destroy` all gained `-input=false` for the same reason. The
  manual `belt init/plan/apply` subcommands (`terraform_command.rb`) stay
  interactive — they inherit a real TTY on purpose.

## 0.6.8

### Added

- **`ttl_attribute` model macro.** `ttl_attribute :expires_at` on a model makes
  `belt setup tables` emit `ttl { attribute_name = "expiresAt", enabled = true }`
  for its table. A string is used verbatim. `belt explain models`. (Fizzy #1796)

### Fixed

- **`belt setup tables` no longer silently drops `ttl` blocks.** A hand-added `ttl`,
  or any other table block or setting the models don't produce (`stream_enabled`,
  `server_side_encryption`, …), now counts as dropped infrastructure like a
  hand-added GSI. Interactive runs prompt, and generator auto-syncs (`belt g policies`
  and friends) skip the file. Hand-written comments the regen removes are now
  reported instead of vanishing quietly. (Fizzy #1796)

## 0.6.7

### Changed

- **Non-prod deploys auto-approve by default.** `belt deploy <env>` no longer
  prompts for confirmation when the environment isn't `prod`/`production` — the
  Terraform plan is applied straight away. `prod` still prompts unless you pass
  `--auto`. Pass `--confirm` (alias `--no-auto`) to force the prompt on any
  environment. No more typing `--auto` on every dev deploy.

## 0.6.6

### Added

- **SEO/AEO by default for React frontends.** `belt generate frontend react` now
  prerenders every public page listed in `src/seo.js` at build time (React SSR via
  `src/entry-server.jsx` + `scripts/prerender.js`), so crawlers and AI answer engines
  that don't run JavaScript get real content plus a per-page `<title>`, description,
  canonical URL, Open Graph tags and JSON-LD. The build also writes `robots.txt`,
  `sitemap.xml` and `llms.txt`. Only `prod` is indexable by default; every other
  environment ships `Disallow: /` + `noindex`. `belt explain seo`. (Fizzy #1385)
- **`belt deploy frontend` uploads prerendered pages** to their extensionless S3 keys
  as `text/html`, passes `BELT_ENV` and `VITE_SITE_URL` to the build, and serves HTML,
  `robots.txt`, `sitemap.xml` and `llms.txt` with `no-cache` instead of the immutable
  header meant for hashed assets.

## 0.6.5

### Added

- **Per-route throttling in `routes.rb`.** Any route or resource accepts
  `throttle: { rate: 2, burst: 5 }` (requests/second + burst). `belt routes -f json` emits it
  as `throttle` on the route and conveyor-belt 0.0.20+ applies it as API Gateway stage method
  settings, winning over the Lambda's `throttle:` in `config/lambda/<fn>.yml`. Malformed values
  raise at load time. (Fizzy #1756)

## 0.6.4

### Added

- **Plugins can register top-level commands.** A gem that ships
  `lib/belt/commands/<name>_command.rb` defining `Belt::Commands::<Name>Command.run(args)`
  gets `belt <name> ...` (underscores in the file name become hyphens), listed under
  "Plugin Commands" in `belt --help`. Discovery mirrors `GeneratorRegistry`
  (`Belt::CLI::CommandRegistry`). Optional `.description` for help text and `.standalone?`
  to run outside a Belt project. Built-in commands and terraform actions win on a name
  clash. `belt help` / `belt --help` / `belt -h` now print usage and exit 0.

### Fixed

- **The data-migrations step of `belt deploy` no longer fails with "You have already
  activated json X, but your Gemfile requires json Y".** The child `belt db:migrate` now
  starts with the app's bundle loaded (`BUNDLE_GEMFILE` + `-rbundler/setup`), so the belt
  CLI's own `require 'json'` can't activate a newer json than the app's lockfile pins.
- **A fresh environment's Lambdas missing their `config/lambda/*.yml` `env_vars`** (nested
  envs especially, since they are always created fresh) is fixed in conveyor-belt 0.0.19:
  the provider's create path read only the HCL `lambda_config` map and ignored
  `lambda_config_dir`, so the YAML env vars, `iam_policy_arns` and triggers landed only on
  a second deploy. Existing apps on `version = "~> 0.0.16"` pick it up with
  `terraform init -upgrade` in the env's infrastructure directory.

## 0.6.3

### Added

- **Data migrations.** `db/migrate/<timestamp>_<name>.rb` files define `Belt::Migration`
  subclasses whose `up` runs in the booted app context (same as `belt console`).
  `belt deploy <env>` runs pending ones after terraform apply and the nested-env data copy
  (also after `--rebuild`; opt out with `--skip-migrations`). Each version runs once per
  environment, nested envs included, recorded in SSM at
  `/belt/<app>/<env>/schema_migrations/<version>`. A failed migration stays pending, the
  deploy carries on and exits non-zero. New `belt db:migrate [env]` and
  `belt db:migrate:status [env]` run or check them by hand. See `belt explain migrations`.

## 0.6.2

### Fixed

- **First deploy of a new env with a `domain` no longer fails at plan.** The generated
  module keyed `aws_route53_record.cert_validation` by the ACM validation CNAME name,
  which is unknown until the cert exists, so `belt plan`/`belt deploy` on a brand-new
  standalone env failed with `Invalid for_each argument` and needed a `-target` apply
  of the cert first. The record is now `aws_route53_record.acm_validation`, keyed by
  the env's domain (known at plan). A `removed` block forgets old `cert_validation`
  instances without deleting the live CNAME. The module now needs Terraform >= 1.7.
  Existing apps: see [UPGRADING.md](UPGRADING.md#acm-validation-record-062).

## 0.6.1

### Fixed

- **`before_action` now halts the request when it produces a response.** The docs said
  a callback could halt by calling `error_response`, but `dispatch` ignored callback
  output and ran the action anyway, so the action's response replaced the error. A
  guard like `error_response('Forbidden', 403) unless admin?` let everyone through.
  Now, once a callback calls a response helper (`error_response`, `success_response`,
  `html_response`, `head`, `render`) or returns a response, the remaining callbacks, the
  action and the `after_action`s are skipped and that response is returned
  (Rails-style). Apps that worked around this with inline guards in each action keep
  working; the inline checks are now redundant.

## 0.6.0

### Added

- **Ruby 4.0.** New apps and environments now run on the `ruby4.0` Lambda runtime.
  The generated `infrastructure/<env>/main.tf` sets `ruby_version = "4.0"` on the
  conveyor-belt provider (one setting for runtime + gem build image), and both
  generated `main.tf` files now pin conveyor-belt `~> 0.0.16`, the first release that
  migrates already-deployed functions when `ruby_version` changes. Belt, activeitem,
  lambda_loadout, belt-pay and belt-messaging all pass their suites on Ruby 4.0. CI now
  tests 3.3, 3.4 and 4.0. Existing apps: see [UPGRADING.md](UPGRADING.md#ruby-34--40).

### Fixed

- **`belt deploy <env> --rebuild` builds gems for the runtime the function actually
  runs.** It used to look for `ruby_version` in `terraform state show conveyor_belt.main`,
  but that's a provider setting and never appears in resource state, so `--rebuild`
  always compiled in `build-ruby3.4`. On a `ruby4.0` function that ships a
  `vendor/bundle/ruby/3.4.0` bundle Ruby 4 can't load. Image selection is now: resource
  `docker_build_image` → the live function's runtime → `ruby_version` in the env's
  `main.tf` → `build-ruby3.4`.
- Removed `runtime: ruby3.3` from the `config/lambda/*.yml` examples in the docs.
  conveyor-belt ignores that key; the runtime comes from the provider's `ruby_version`.

## 0.5.3

### Fixed

- **New apps now package `lambda/config/` into every Lambda.** The generated
  `infrastructure/modules/app/main.tf` listed `lambda_shared_dirs` without `config`, so
  `lambda/config/environment.rb` never reached `/var/task`. Handlers generated by
  belt-pay (`pay_webhooks.rb`) and belt-messaging (`messaging_events.rb`) start with
  `require_relative 'config/environment'`, so they crashed on init with
  `cannot load such file -- /var/task/config/environment`. Existing apps: add `"config"`
  to `lambda_shared_dirs` in `infrastructure/modules/app/main.tf` and redeploy.

## 0.5.2

### Added

- **`belt logs` now surfaces extra structured fields on each log line.** Any custom
  keys passed to the structured logger (e.g. `sku`, `mode`, `user_id`) are rendered as
  dim `key=value` pairs appended to ERROR, WARN, and generic leveled log lines. Keys
  already shown elsewhere or too noisy to repeat (`level`, `message`, `timestamp`,
  `request_id`, `action`, `backtrace`, etc.) are filtered out, and `nil` values are
  skipped. Non-string values are JSON-encoded so structured context stays readable.

## 0.5.0

### Added

- **In-process e2e test harness (`require 'belt/testing'`).** Belt now ships the real
  request path as a reusable test tier: a synthetic API Gateway event routed through the
  real `Belt::ActionRouter` — no AWS, no HTTP server, no browser. It sits between
  controller unit tests (which dispatch an action directly and never touch routing) and
  full cloud e2e. `Belt::Testing::E2E::Client` wraps one router and returns a parsed
  `Response` (`status` / `headers` / `body` / `json`, with `ok?` and `[]`);
  `Belt::Testing::E2E::Helpers` mixes `api_get` / `api_post` / `api_put` / `api_patch` /
  `api_delete` / `api_request` and a `cognito_claims` builder into `Minitest::Test` or
  RSpec example groups; and `Belt::Testing::E2E.manifest_from_belt_routes(app_root:)`
  builds the router manifest from the app's own `belt routes -f json` so the harness can't
  drift from Belt's route-building internals. The module is opt-in and never loaded by
  `require 'belt'`, so it stays out of the production Lambda path. App-specific seams
  (DynamoDB Local, Cognito claims, external services like Bedrock/Stripe/S3) stay in the
  app's own test boot — Belt owns only the generic request mechanics. See
  `belt explain testing`.

## 0.4.8

### Added

- **`belt deploy` auto-bootstraps the ACM certificate on first deploy.** First-time
  deploys hit the classic ACM chicken-and-egg problem: `terraform plan` fails because
  `domain_validation_options` aren't known until the certificate is applied. Belt now
  detects that error pattern, runs
  `terraform apply -target=module.app.aws_acm_certificate.app` to create the certificate,
  and re-runs the plan automatically. No manual terraform commands needed — first-time
  deploys just work. This is a one-time bootstrap; subsequent deploys run normally since
  the certificate already exists.

## 0.4.7

### Bug Fix

- **`apex_dns_sync` now publishes SES DKIM CNAMEs to the root zone.** Apex
  environments delegate the bare domain to the shared-services root zone, so DNS
  records written only to the prod-account zone never reach the internet.
  `ApexDnsSync` already mirrored apex/www/api A aliases and ACM validation CNAMEs
  into the root zone, but not the 3 SES DKIM CNAMEs — leaving SES domain email at
  the apex stuck in `PENDING` / `HOST_NOT_FOUND` with every send rejected.
  `#run` now reads the domain identity's DKIM tokens from SES (under the prod
  profile) and upserts `<token>._domainkey.<domain>` → `<token>.dkim.amazonses.com`
  into the root zone via the same cross-account write path. No-ops silently when
  the domain has no SES identity, so email-less apps are unaffected.

## 0.4.6

### Added

- **Agent Skill (`SKILL.md`) — installable via `npx skills add stowzilla/belt`.**
  A root-level `SKILL.md` with trigger-rich frontmatter, a lean activation body
  (core patterns + decision guide), and on-demand `references/` docs (CLI, routing,
  controllers, models+auth, deploy/ops, plugins). A CI workflow validates the
  frontmatter and that every reference link resolves.
- **`SKILL.md` + `references/` now ship inside the `belt` gem.** The gemspec
  `files` manifest was extended so a `gem install belt` lands the skill on disk
  alongside the runtime. The `skills` CLI resolves git repos and local paths (not
  RubyGems), so a gem install won't *auto-register* the skill — but the files are
  present and can be picked up via a local-path install
  (`npx skills add <gem-install-dir>`), and belt.dev tooling can vendor them.

### Bug Fix

- **`belt deploy frontend` now explains *why* the S3 bucket lookup failed.**
  Previously any nil bucket output produced the same misleading
  `Could not determine S3 bucket. Run belt apply <env> first.` — even when the env
  had simply never been applied, or when the AWS profile/SSO session had expired.
  `fetch_tf_output` swallows terraform's stderr, so the real cause was invisible.
  The frontend deploy now re-probes terraform with stderr captured and emits a
  targeted message for three cases: no Terraform state yet (provision the backend
  first), a credential/SSO failure (fix the `aws_profile` / run `aws sso login`),
  or an applied backend that's missing the frontend's bucket output (check
  `config/frontends.yml`). This surfaces most often during ephemeral environment
  setup, where the frontend step can run before the backend is applied.

## 0.4.3

### Bug Fix

- **`belt deploy` preflight no longer false-fails on `belongs_to ..., index: false`.**
  The deploy preflight added in 0.4.2 demanded a `{Assoc}Index` GSI for *every*
  `belongs_to`, ignoring `index: false` and `index: 'CustomName'` — the exact
  opt-outs the table generator honours. The two halves of the gem disagreed: a
  model that opts out (its reverse lookup is covered by another GSI, or it doesn't
  need one) got a passing `belt setup tables` and a failing `belt deploy`, with no
  way out but `--force`-ing the generator or pinning back to 0.4.1. The preflight's
  index extraction now mirrors the generator exactly: it skips `index: false` and
  honours an explicit `index: 'Name'`. `foreign_key:`-remapped associations
  (`belongs_to :user, foreign_key: 'cognito_sub', index: false`) no longer demand a
  phantom `UserIndex` either.

## Unreleased

## 0.4.5

### Feature

- **`belt db:copy <from-env> <to-env>` — copy DynamoDB data between environments on demand.**
  Promotes the `DynamoCopier` used by nested (PR-preview) deploys into a standalone
  command, so you can pull one environment's data into another whenever you want
  (e.g. prod data into dev for realistic seed data), not just on a nested-env deploy.
  Matches tables by name suffix after stripping each environment's `<app>-<env>-`
  prefix. Destination tables that already have data are skipped by default (safe to
  re-run); pass `--force` to overwrite them. Source/destination AWS profiles are
  resolved independently from each environment's `infrastructure/<env>/belt.rb`
  (`config.aws_profile`), or overridden with `--from-profile` / `--to-profile` —
  needed when source and destination live in different AWS accounts (e.g. prod vs.
  dev). See `belt explain data_seeding`.

  Cognito identities are per-environment (each environment has its own user pool,
  so the same person has a different `sub` in each), so `db:copy` re-anchors
  Cognito-sub foreign keys (e.g. a membership's `cognito_sub`) to the destination
  environment's user with the matching email, and leaves the destination's own
  `users` table untouched. Without this a copied row points at a `sub` that doesn't
  exist in the destination pool and silently vanishes (a copied project you can't
  see). Rows whose email has no destination user yet have the stale sub cleared so
  they read as unclaimed (e.g. a pending invitation) rather than dangling. The same
  re-anchoring now runs in the nested-env deploy hook. Pass `--no-remap-identity` to
  copy those references verbatim.

- **`belt db:seed [environment]` — Rails-style `config/seeds.rb`.**
  Loads `config/seeds.rb` in the same booted context `belt console` uses (models,
  ActiveItem, `ENVIRONMENT` set), targeting the resolved environment's tables.
  Honours `BELT_ENV` or an explicit environment argument, and prompts for
  confirmation against `prod` like `belt console` does. Refuses to run if the
  target environment already has data in any matching table — pass `--force` to
  seed anyway (seeds.rb is responsible for its own idempotency if re-run).
  `belt new` now scaffolds a starter `config/seeds.rb` with usage notes.

## 0.4.4

### Bug Fix

- **Gateway-level `scope path:` with a param segment no longer emits malformed paths.**
  A gateway-level `scope path: 'accounts/:account_id'` used to leak the raw Rails-style
  `:account_id` segment straight into route paths (`/accounts/:account_id/changes`)
  instead of the API Gateway `{account_id}` form, and — worse — a bare-param scope with a
  path that didn't start with `/` (e.g. `get 'summary'`) produced fused garbage like
  `/accounts/{account_idsummary}`. It also folded the param segment into the derived
  controller module (`accounts/:account_id/changes`). Now `build_path` joins the scope
  prefix and route path with exactly one `/` and normalizes `:param` → `{param}`, and
  the controller module is derived only from the scope's *static* segments (matching
  Rails, where `scope path:` shapes the URL, not the module). Static-only scopes
  (`scope path: 'admin'` → `admin/users`) are unchanged. A scope nested inside a
  `resources` block was already fine; only the gateway-level case was broken.

- **`belt setup tables` no longer silently clobbers hand-added tables/GSIs.**
  Regenerating `dynamodb.tf` is a full overwrite from `lambda/models/*.rb`, so a
  table or `global_secondary_index` added straight into the `.tf` file — one the
  models don't declare — used to vanish on the next run. Dropping a live GSI is
  not harmless: queries against it start failing. The generator now diffs the
  existing file and, when the regen would remove infrastructure it can't
  re-derive, it warns and lists exactly what would disappear. An interactive run
  prompts before overwriting; a generator auto-sync refuses and leaves the file
  untouched. Pass `--force` (`-f`/`--yes`/`-y`) to overwrite anyway. The
  `dynamodb.tf` header comment now spells out this behavior too. (Fixes the
  misleading "harmless diff" framing in the 0.4.0 notes below.)

- **Apply environment AWS profile in `belt deploy frontend`, `belt frontend env`, `belt logs`, and `belt server`**:
  Standalone frontend deployment (`belt deploy frontend <env>`), frontend env generation (`belt frontend env <env>`),
  log viewing (`belt logs`), and the local dev server (`belt server`) now load `infrastructure/<env>/belt.rb`
  and apply its configured `aws_profile` and environment variables. Previously, running `belt deploy frontend <env>`
  directly would query Terraform outputs without the environment's AWS profile, causing a 403 against remote S3
  state backends and aborting with `Error: Could not determine S3 bucket. Run belt apply <env> first.`

## 0.4.1

### Feature

- **`belt dns doctor`**: New diagnostic command that checks DNS health across all
  environments. Shows zone status, NS delegation, ACM certificate state, and
  API Gateway custom domain configuration. Use `--env prod` to check a specific
  environment only.

  ```bash
  belt dns doctor
  belt dns doctor --env prod
  ```

- **`belt dns sync-validation`**: New command to sync ACM validation CNAMEs from
  an environment's zone to the root zone. Needed for apex domains (e.g., prod →
  `example.com`) where the root zone is authoritative for the apex domain.

  ```bash
  belt dns sync-validation prod
  ```

- **Auto-sync ACM validation for apex environments**: `belt deploy prod` now
  automatically syncs ACM validation CNAMEs to the root zone when deploying
  environments that use the apex domain. No manual intervention needed — the
  "prod is special" logic is handled by Belt internally.

  This fixes the issue where prod ACM certificates would timeout waiting for
  validation because the validation CNAMEs were created in the prod zone, but
  ACM validates against the authoritative zone (the root zone managed by
  `infrastructure/dns`).

### Bug Fix

- **Fix misleading nested environment domain announcement**: `belt generate
  environment <name> <parent>` printed `Domain will be:
  api.<env>.<parent>.<domain>`, but the deployed infrastructure actually uses
  the single-level `api-<env>.<parent>.<domain>` form (the `api-` prefix keeps
  the host under the parent's `*.<parent>.<domain>` wildcard cert). The message
  now matches the real deployed domain. Infrastructure was already correct —
  only the CLI output was wrong.

## 0.4.0

### New Features

- **`cognito_authenticatable` — Cognito identity in one line.** Everything an app used
  to hand-write to turn a JWT into a user record now lives in the gem, Devise-style:

  ```ruby
  class User < ApplicationRecord
    cognito_authenticatable
  end
  ```

  That supplies the Cognito `sub` as primary key, the identity attributes
  (`email`, `name`, `role`, `email_verified`, `last_seen_on`), an `EmailIndex` GSI,
  `.sync_from_claims!` / `.for_sub` / `.for_email`, and `#admin?`. The app's model is
  left holding only the app's own domain.

  Controllers get `current_user`, `user_signed_in?`, `authenticate_user!`, and
  `cognito_admin?` with no `include` and no configuration — `BeltController::Base`
  mixes them in. Both token shapes are handled (a pre-verified API Gateway authorizer
  claim set, or a raw `Authorization: Bearer` ID token the Lambda decodes and checks
  for expiry, issuer, and `token_use`).

  Rows are provisioned just-in-time on the first authenticated request and refreshed
  only on drift, so an unchanged user costs one `GetItem` and no write. Hook your own
  behaviour off that moment with `#after_cognito_sync`.

  Options: `roles:`, `default_role:`, `email_index:`. Configure with
  `Belt.configure { |c| c.authentication.user_class = 'Account' }`. Full docs:
  `belt explain authentication`.

- **`belt generate auth` scaffolds the user model.** It writes `lambda/models/user.rb`
  (never overwriting an existing one) and regenerates `dynamodb.tf` so the `users`
  table and its `EmailIndex` exist. `belt setup tables` now recognizes the macro, so a
  model that declares `cognito_authenticatable` gets its GSI without an explicit
  `indexes()` call.

### Bug Fix

- **`belt setup tables` respected `belongs_to ..., index: false`.** It didn't. ActiveItem
  skips registering an association index when told to, but the table generator created
  the convention GSI anyway — on a `fooId` attribute the model never writes, so the
  index silently indexed nothing while costing storage. It now skips those declarations.
  Regenerating `dynamodb.tf` in a project that uses `index: false` will therefore drop
  the dead GSIs; that's a real (if harmless) Terraform diff, so look before you apply.

### Internal

- `Belt::AuthenticationError` and friends moved to `lib/belt/errors.rb` so they can be
  required without pulling in the whole gem. No API change.

### Upgrading

- Upgrade is additive — nothing breaks by bumping to 0.4.0. To adopt
  `cognito_authenticatable` in an existing app (and for the one `index: false` diff to
  watch even if you don't), see [UPGRADING.md](UPGRADING.md).

## 0.3.43

### Bug Fix

- **Fix nested resource member parameter conflicts**: Extends the fix from 0.3.41
  to also cover deeply nested resources and custom member actions. Previously,
  resources nested inside other nested resources (e.g., `epics` inside `projects`
  with a block) still used `{id}` for member routes while custom member actions
  (like `post :test, on: :member`) used `{param_name}`.

  This fixes the error for routes like:
  ```
  /projects/{project_id}/webhooks/{id}           # show/update/destroy
  /projects/{project_id}/webhooks/{webhook_id}/test  # custom member action
  ```

  Now both use consistent parameter names when the resource has a block:
  ```
  /projects/{project_id}/webhooks/{webhook_id}
  /projects/{project_id}/webhooks/{webhook_id}/test
  ```

## 0.3.42

### New Features

- **Auto-sync apex DNS records**: When deploying to a production/apex environment,
  `belt deploy` now automatically syncs A alias records (apex, www, api) to the
  root zone in your shared DNS account. No more manual DNS steps for prod deploys.

- **`belt dns doctor`**: New diagnostic command showing DNS health across all
  environments — zone status, NS delegation, ACM certificates, and resolution tests.

## 0.3.41

### Bug Fix

- **Fix API Gateway sibling path parameter conflict**: When a resource has nested
  resources (a block), member routes (show, update, destroy) now use `{param_name}`
  (e.g., `{project_id}`) instead of `{id}` to match the nested routes. This prevents
  API Gateway from rejecting routes due to sibling path segments having different
  parameter names.

  Without nested resources (no block):
  ```
  GET  /posts/{id}
  PUT  /posts/{id}
  DELETE /posts/{id}
  ```

  With nested resources:
  ```
  GET  /projects/{project_id}
  PUT  /projects/{project_id}
  DELETE /projects/{project_id}
  GET  /projects/{project_id}/epics
  GET  /projects/{project_id}/epics/{id}
  ```

  This fixes the error: "Unable to create resource at path '...': A sibling ({id})
  of this resource already has a variable path part".

## 0.3.40

### Breaking Change

- **Rails-style `{id}` for member routes**: Member routes (show, update, destroy)
  now use `{id}` instead of `{singular_id}`. This matches Rails conventions where
  the resource being operated on uses `:id`, and only parent resources use prefixed
  names like `:project_id`.

  Before:
  ```
  GET  /projects/{project_id}
  GET  /projects/{project_id}/epics/{epic_id}
  ```

  After:
  ```
  GET  /projects/{id}
  GET  /projects/{project_id}/epics/{id}
  ```

  Parent resources in nested routes still use `{singular_id}` (e.g., `{project_id}`,
  `{epic_id}` when they are parents of nested resources).

## 0.3.39

### Enhancement

- **Auto-load `application_controller.rb` per gateway**: `Belt::LambdaHandler`
  now requires each gateway's `application_controller.rb` before its sibling
  controllers, mirroring the existing model convention (`application_record.rb`
  loads first). Controllers can inherit from `ApplicationController` without an
  explicit `require_relative 'application_controller'` — Belt handles ordering,
  matching Rails. The `belt generate controller` template no longer emits the
  redundant `require_relative`, keeping loading a single framework concern.

## 0.3.38

### Enhancement

- **Rails-like `namespace` inside nested resources**: The `NestedResourceBuilder`
  now supports `namespace` blocks that add both a path prefix AND a controller
  module prefix, just like Rails. This provides 99% Rails compatibility for
  nested route organization.

  ```ruby
  resources :projects do
    namespace :admin do
      resources :users   # → /projects/:project_id/admin/users → admin/users controller
    end
  end
  ```

  Namespaces can be nested and inherit auth/tables options:

  ```ruby
  resources :projects do
    namespace :admin, auth: :iam, tables: [:audit_log] do
      namespace :v2 do
        resources :settings, only: [:index]  # → admin/v2/settings controller
      end
    end
  end
  ```

- **`scope module:` option inside nested resources**: The existing `scope` method
  now supports the `module:` option for Rails-like controller module prefixing
  without adding a path prefix.

  ```ruby
  resources :projects do
    scope module: 'v2' do
      resources :users   # → /projects/:project_id/users → v2/users controller
    end
  end
  ```

## 0.3.37

### Enhancement

- **DRYer routing DSL with Rails-like `scope` inside nested resources**: The
  `NestedResourceBuilder` now supports `scope` blocks for grouping routes with
  shared options (path prefix, controller, tables, auth). This enables much
  cleaner route definitions when multiple routes share the same controller or
  tables.

  **Before:**
  ```ruby
  resources :projects do
    get 'billing', controller: :billing, action: :show, tables: [:memberships]
    post 'billing/checkout', controller: :billing, action: :checkout, tables: [:memberships]
    post 'billing/subscribe', controller: :billing, action: :subscribe, tables: [:memberships]
  end
  ```

  **After:**
  ```ruby
  resources :projects do
    scope path: 'billing', controller: :billing, tables: [:memberships] do
      get '/', action: :show
      post :checkout
      post :subscribe
    end
  end
  ```

- **Singular `resource` inside nested resources**: You can now use `resource`
  (singular) inside a `resources` block for nested singular resources like
  `:billing`, `:token_usage`, or `:profile`.

  ```ruby
  resources :projects do
    resource :billing, only: [:show], tables: [:memberships]
    resource :token_usage, only: [:show]
  end
  ```

- **Action inference from path**: When using symbol arguments or simple string
  paths, the action is now inferred automatically. This works in `member`,
  `collection`, and direct route definitions within resources.

  ```ruby
  resources :webhooks do
    member do
      post :test      # action: :test inferred
    end
  end

  resources :surfaces do
    collection do
      get :teams      # action: :teams inferred
    end
  end

  resources :projects do
    post 'mark-complete'  # action: :mark_complete inferred (hyphens → underscores)
  end
  ```

- **Controller inheritance in member/collection blocks**: Routes defined in
  `member` and `collection` blocks now properly inherit the parent resource's
  controller. This was inconsistent before and sometimes returned `nil`.

  ```ruby
  resources :webhooks do
    member do
      post :test     # controller: 'webhooks' inherited
    end
  end
  ```

## 0.3.32

### Enhancement

- **`belt destroy environment --full` for fully non-interactive teardown**: Added
  a `--full` / `-y` flag that tears an environment down with zero prompts —
  intended for CI pipelines and agents that spin up ephemeral per-PR
  environments and destroy them on merge. Unlike `--force` (which skips
  terraform and only removes local files), `--full` **always runs
  `terraform destroy`** when terraform state is present, then deletes the local
  `infrastructure/<env>/` files. It also auto-continues past the nested-children
  warning. When no terraform state exists there is nothing to tear down, so the
  destroy step is skipped and only the files are removed.

  ```bash
  belt destroy environment pr-1234 --full
  ```

## 0.3.31

### Bug Fix

- **`belt destroy environment` now uses the environment's AWS profile**: The
  terraform destroy path (and remote-state detection) previously inherited
  whatever `AWS_PROFILE` was in the shell, which could point at the wrong
  account and fail with "No valid credential sources found". It now loads
  `infrastructure/<env>/belt.rb` and applies the configured `aws_profile` and
  env vars before running terraform — matching `belt deploy` and
  `belt terraform`.

## 0.3.16

### Enhancement

- **`belt generate auth --ses-email` for custom email domains**: By default,
  Cognito sends verification emails from `no-reply@verificationemail.com`.
  The new `--ses-email` flag configures Cognito to use Amazon SES instead,
  allowing you to send from your own domain (e.g., `noreply@yourapp.com`).
  
  The generator creates:
  - `cognito_variables.tf` with variables for SES email ARN, from address, and
    optional reply-to address
  - `email_configuration` block in `cognito.tf` with `DEVELOPER` sending mode
  - Example variable values in environment tfvars files
  
  Prerequisites:
  1. Verify your domain or email address in Amazon SES
  2. Move out of SES sandbox for production use
  
  Usage: `belt g auth --ses-email`

## 0.3.15

### Bug Fix

- **`belt generate auth` NEW_PASSWORD_REQUIRED challenge sent `email` even when
  the user already had it**: The 0.3.14 fix always passed `{ email }` to
  `completeNewPasswordChallenge`. That fixed pools where `email` was missing, but
  broke the common case where the user already has `email` set (e.g. created via
  `admin-create-user` with an email) — Cognito rejects that with a 400
  `NotAuthorizedException: Cannot modify an already provided email`. The template
  now reads the `requiredAttributes` list Cognito provides in the
  `newPasswordRequired` callback and supplies `email` **only when Cognito actually
  requires it**. Users with email already set complete the challenge without
  re-sending it; users missing email still get it supplied. Handles both cases.

## 0.3.14

### Bug Fix

- **`belt generate auth` NEW_PASSWORD_REQUIRED challenge dropped the email
  attribute**: The generated `auth.js` `completeNewPassword` passed an empty
  attributes object (`{}`) to `completeNewPasswordChallenge`. On user pools that
  require `email`, admin-created users completing the `NEW_PASSWORD_REQUIRED`
  challenge (which don't have `email` set yet) got a 400 `Invalid attributes
  given, email is missing`. The template now supplies `{ email }` (the username
  is the email) so the challenge completes. `Login.jsx` already passed the email
  in, so no change was needed there.

## 0.3.13

### Security Fix

- **`belt generate auth` sent passwords in plaintext**: The generated `auth.js`
  used the raw `@aws-sdk/client-cognito-identity-provider` with
  `AuthFlow: 'USER_PASSWORD_AUTH'`, which puts the user's cleartext `PASSWORD` in
  the `InitiateAuth` request payload (visible in devtools, proxies, and any request
  logging). The template now uses `amazon-cognito-identity-js`, which authenticates
  via SRP (Secure Remote Password) — the password never leaves the browser, only the
  `SRP_A` proof is transmitted. `signIn` and the `NEW_PASSWORD_REQUIRED` challenge now
  run over SRP; `signUp`/`confirmSignUp` are unchanged in behavior but route through the
  same library.
- The generator now installs `amazon-cognito-identity-js` instead of
  `@aws-sdk/client-cognito-identity-provider`.
- SRP requires the User Pool ID client-side, so `auth.js` now reads
  `VITE_COGNITO_USER_POOL_ID` (already emitted by the auth generator's terraform
  outputs and present in `env.yml.example`).

## 0.3.12

### Bug Fix

- **`env.yml.example` Cognito client ID typo**: The example env map referenced
  `cognito_user_pool_client_id` as the terraform output name for
  `VITE_COGNITO_CLIENT_ID`, but the correct output name is `cognito_client_id`.
  Users following the tutorial would uncomment the line and get a missing-output
  warning on deploy. Fixed in the template, CLI help text, and docs.

## 0.3.11

### Bug Fix

- **`belt deploy` skips route generation on first deploy**: The `generate_routes`
  method would silently bail if `lambda/lib/routes/` didn't already exist on disk.
  Since this directory is gitignored (it's a generated build artifact), a fresh clone
  or first deploy would package the Lambda without route manifests, causing a
  `LoadError` at cold start. Now creates the directory with `mkdir_p` before running
  route generation.

## 0.3.10

### Bug Fix

- **`api_url` output missing base path for custom domains**: When a custom domain is
  configured (e.g. `api.dev.example.com`), the `api_url` terraform output was missing
  the gateway's base path segment. Conveyor-belt maps each gateway to a base path
  (gateway "api" → path `/api`), so the correct URL is
  `https://api.dev.example.com/api` not `https://api.dev.example.com`. The frontend
  would get the wrong `VITE_API_URL` and hit a 403 on the custom domain root.

## 0.3.9

### Bug Fix

- **`belt setup frontend` with underscored app names**: The 0.3.8 fix placed
  `local.s3_safe_name` in `dns.tf` but `belt setup frontend` only regenerates
  `frontend.tf`, causing an "undeclared local value" error on existing apps.
  The bucket name now uses inline `replace(var.app_name, "_", "-")` directly in
  `frontend.tf`, making it fully self-contained with no cross-file dependency.

## 0.3.8

### Bug Fix

- **S3 bucket naming with underscored app names**: The module template now sanitizes
  `var.app_name` for S3 bucket names by replacing underscores with hyphens. Apps named
  with underscores (e.g. `feature_parity`) previously generated invalid bucket names
  since S3 follows DNS naming rules which prohibit underscores.

## 0.3.7

### Bug Fix

- **App name detection in worktrees**: `detect_app_name` now checks
  `infrastructure/*/variables.tf` for `variable "app_name" { default = "..." }`
  before falling back to the directory name. Fixes incorrect Lambda function
  lookups (e.g. `belt logs`) when running from a git worktree whose directory
  name doesn't match the actual app name.

## 0.3.6

### Enhancement

- **Per-action request_model**: `request_model` on `resources` now accepts a Hash
  to specify different validation schemas per action:
  ```ruby
  resources :items, request_model: { create: :create_item, update: :update_item }
  ```
  Symbol style (uniform for all body verbs) still works unchanged.

- **Convention-based request_model inference**: When no explicit `request_model` is
  set on a resource route, `belt routes` auto-discovers matching contracts from
  `contracts.rb` using a naming cascade:
  1. `:<verb>_<gateway>_<singular_resource>` (e.g. `:create_customer_item`)
  2. `:<verb>_<singular_resource>` (e.g. `:create_item`)

  Only applies to body-accepting verbs (POST/PUT/PATCH). Explicit `request_model:`
  always takes priority. No matching contract = no validation (same as before).

- **Convention-based response_model inference**: When no explicit `response_model` is
  set on a resource route, `belt routes` auto-discovers a matching response model
  from `contracts.rb` using the singular resource name.
  e.g. `resources :items` → looks for `model :item` → auto-wires `response_model: :item`.
  Applies to all verbs. Explicit `response_model:` always takes priority.

## 0.3.5

### Enhancement

- **Multiple frontends**: Frontend directory is no longer hardcoded to `frontend/`.
  Declare named SPAs in `config/frontends.yml` (path, dist dir, terraform output names).
  `belt generate frontend react --name ops --path ops-app` scaffolds an additional app.
  Generators, `belt server`, `belt frontend env`, and `belt deploy frontend` accept
  `--frontend NAME`. `belt deploy frontend <env>` deploys all configured frontends;
  pass `--frontend` to target one. Existing single-`frontend/` apps keep working
  with no config file.
- **Sidecar Lambda zips**: `belt deploy` / `belt plan` / `belt apply` build zip
  artifacts that Terraform `filebase64sha256` needs at plan time (e.g. Stowzilla's
  Node `image-processor`). Node packages are installed in Docker on linux/amd64
  so native addons match Lambda. Missing zips are built automatically; unchanged
  sources skip the rebuild.

### Bug fix

- **Frontend CloudFront invalidation**: `belt deploy frontend` no longer prints
  terraform's "output not found" error when a named frontend sets
  `cloudfront_domain_output` instead of a distribution-id output. Missing
  terraform outputs are read with stderr silenced.

## 0.3.4

### Enhancement

- **Flexible config file extensions**: Lambda config files (`config/lambda/*.yml`) and frontend env maps (`frontend/env.yml`, `.belt/frontend_env.yml`) now also accept `.yaml` as a file extension. (#1124)

## 0.3.2

### Bug fix

- **Table name normalization**: Route JSON output now uses hyphens instead of underscores in inferred table names, matching the ActiveItem convention (e.g., `user-sessions` instead of `user_sessions`). (#51)

## 0.3.1

Version bump only — tagged release for internal tracking.

## 0.3.0

Version bump only — no code changes from 0.2.21.

**Why 0.3.0 instead of another patch?** The route DSL changes in 0.2.21 (`gateway`/`function`/`namespace`/`scope`) were a minor-version level change (new features, new keywords). RubyGems doesn't allow republishing the same version, so we're bumping to 0.3.0 to correct the semver trajectory.

If you're on 0.2.21, you already have the DSL changes. This release is purely for version hygiene.

## 0.2.21

### Route DSL: `gateway`, `function`, `namespace`, and `scope` keywords

The route DSL now uses terminology that matches AWS infrastructure:

- **`gateway`** — Creates an API Gateway with a default Lambda function of the same name (replaces top-level `namespace`)
- **`function`** — Targets enclosed routes to a different Lambda function
- **`namespace`** — Rails-like path + module prefix (e.g., `/admin/users` with `admin/users` controller). Does NOT change Lambda target.
- **`scope`** — Flexible grouping with `path:`, `module:`, `auth:`, `tables:` options. Does NOT change Lambda target.

```ruby
Belt.application.routes.draw do
  gateway :api, auth: :cognito do
    resources :posts                    # → lambda: "api", path: /posts

    function :onboarding do
      resources :steps                  # → lambda: "onboarding", path: /steps
    end

    namespace :admin do
      resources :users                  # → lambda: "api", path: /admin/users, controller: "admin/users"
    end

    scope path: 'v2', module: 'v2' do
      resources :widgets                # → lambda: "api", path: /v2/widgets, controller: "v2/widgets"
    end
  end
end
```

**ActionRouter** now accepts `gateway:` keyword (preferred):

```ruby
ROUTER = Belt::ActionRouter.new(routes: Routes::API, gateway: 'api')
```

**100% backward compatible:** `namespace :api do` at top level still works (aliased to `gateway`), and `ActionRouter.new(namespace: 'api')` still works.

## 0.2.18

### New generator: `belt generate auth`

Scaffolds Cognito user pool infrastructure for authentication. Creates the user pool, client, and wires `cognito_user_pool_arns` into the conveyor-belt resource automatically.

```bash
belt g auth                    # Single pool: "main"
belt g auth web mobile         # Multiple pools (e.g., web + mobile clients)
belt g auth web android ios    # Three pools
belt destroy auth              # Remove generated files
```

What it generates:
- `infrastructure/modules/app/cognito.tf` — User pool + client with sensible defaults (password policy, email verification, deletion protection in prod)
- `infrastructure/modules/app/cognito_outputs.tf` — Pool ID, ARN, and client ID outputs
- Patches `main.tf` to pass `cognito_user_pool_arns` to the conveyor-belt resource

Multiple pools are supported out of the box — each gets a suffixed name (e.g., `myapp-prod-web`, `myapp-prod-mobile`) and its own set of outputs.

## 0.2.12

### Rename: `routes.tf.rb` → `routes.rb`, `schema.tf.rb` → `contracts.rb`

The `.tf.rb` extension was a vestige of when these files produced HCL output — that hasn't been the case for a while. New apps now get clean, Rails-familiar names:

- `config/routes.rb` — API route definitions
- `config/contracts.rb` — API request/response contracts

**Backward compatible:** All detection helpers (`Belt.root`, `Belt.routes_file`, `Belt.contracts_file`, `find_routes_file_path`, `find_contracts_file_path`) check new names first, then fall back to `*.tf.rb` and `infrastructure/` paths. Existing apps continue working without changes.

### New command: `belt contracts`

Dedicated CLI command for inspecting API contracts, separate from `belt routes`:

```bash
belt contracts                    # Human-readable table of request/response models
belt contracts -f json            # JSON output (for tooling/CI)
belt contracts -g post            # Filter by pattern
belt contracts --file path.rb     # Explicit file override
```

Previously, contracts were only accessible as a side-effect of `belt routes -f json --schema <file>`. Now they have their own first-class command. `belt routes -f json` continues to include models for backward compatibility.

### Other changes

- `Belt.schema_file` is now an alias for `Belt.contracts_file`
- `find_schema_file_path` is now an alias for `find_contracts_file_path`
- Module template updated: `source` points to `config/routes.rb`
- All scaffold/generator help text and templates reference new filenames

## 0.2.13

### Template cleanup

- **Model template**: single-line `attr_accessor` instead of one per attribute; removed redundant `to_h` (ActiveItem::Base already provides it)
- **Controller template**: uses implicit response pattern (instance variable assigns) instead of explicit `success_response` calls; `response_status :created` for create actions, `head :no_content` for destroy
- **Gemfile template**: removed `activeitem` and `lambda_loadout` (already belt gem dependencies)
- **gitignore template**: excludes `lambda/lib/routes/` (generated artifact from `belt routes`)
- **Removed `require 'activeitem'`** from api.rb, environment.rb, and application_record.rb templates (belt requires it transitively)
- **Removed `ActiveItem.configure` boilerplate** from api.rb and environment.rb templates (activeitem 0.0.13+ defaults `table_prefix` and `environment` from ENV vars)
- Bumped activeitem dependency to `>= 0.0.13`

## 0.2.11

### Security hardening

- **CORS origin validation**: format validation (scheme required, no paths/queries/fragments), length limit (253 chars) to prevent ReDoS, restrict wildcard matching to valid subdomain chars `[a-z0-9-]`.
- **Security headers** on all responses: `X-Content-Type-Options: nosniff`, `Vary: Origin`; HTML responses also get `X-Frame-Options: DENY` and `Referrer-Policy: strict-origin-when-cross-origin`.
- **Path traversal protection** in `ActionRouter`: strict regex for controller names, reject `..` sequences / absolute paths / backslashes, `realpath` validation in `resolve_from_paths`.
- **Request body size limit** (10 MB): returns 413 for oversized bodies; proper 400 for invalid JSON.

### Safe `belt destroy environment`

Previously `belt destroy environment <name>` immediately deleted the infrastructure directory with no checks — leaving orphaned AWS resources.

Now the command:
1. Checks if Terraform state exists (local `.terraform` dir or remote state)
2. If state found, prompts user to run `terraform destroy` first
3. Requires explicit confirmation before deleting files
4. Supports `--force` (skip prompts) and `--skip-terraform` flags

### Environment generator state bucket fix

The environment generator was writing `belt-terraform-state` as the backend bucket name, missing the account-ID suffix. Now resolves via sibling `backend.tf`, STS `get-caller-identity`, or placeholder (for later `belt setup state` patch).

### Contributing & plugins

- README: **Plugins** and **Contributing** sections — how to contribute to belt, how plugins register via `GeneratorRegistry`, layout used by `belt-messaging` / `belt-pay`, generator checklist for humans and agents.
- **`belt plugin new <name>`** — scaffold a new plugin gem (gemspec, `Belt::<Name>` module, generator stub, RSpec, README, AGENTS.md), similar to `rails plugin new`.
- **`AGENTS.md`** at the belt gem root — agent-oriented map of core layout, CLI, and the plugin/GeneratorRegistry contract (complements README).
- Plugin scaffold includes **`AGENTS.md`** so new plugins match the agent guidance pattern already used by `belt new` apps.

## 0.2.10

### Quiet `belt new` (with optional verbose)

`belt new` prints a short phase summary by default (skeleton, environments, frontend,
bundle, state bucket) instead of every path plus AWS/npm noise.

Use `-v` / `--verbose` for Rails-style per-file `create` lines when you want the
inventory. Nested generators skip their own next-steps banners; the final success
block still owns next steps. State-bucket setup stays non-interactive either way.

### State bucket naming (global uniqueness)

S3 bucket names are a **global** namespace across all AWS accounts. The previous default
`belt-terraform-state` only works for the first account that creates it — everyone else
hits "owned by a different AWS account".

**Fix:** shared bucket is still one-per-account (all apps share it), but the name is now:

```
belt-terraform-state-<account_id>
```

- Still one bucket for all belt apps in an account (state key: `<app>/<env>/terraform.tfstate`)
- `--bucket` still overrides when you want a custom name
- `belt setup state` rewrites `backend.tf` with the resolved name
- Existing installs that already own `belt-terraform-state` can keep using `--bucket belt-terraform-state`

### Implicit responses (Rails-style assigns)

Controllers can set instance variables and skip the explicit `success_response` call:

```ruby
def index
  @posts = Post.all
end

def show
  @post = Post.find(params[:id])
end
```

Belt auto-builds `success_response({ posts: [...] })` / `{ post: {...} }` from assigns set
during the action. Serialization:

- Models → `to_h` (ActiveItem already defines this)
- `ActiveItem::Relation` / Enumerable → map each record via `to_h`
- Nested hashes/arrays recurse

Explicit `success_response` / `error_response` / `html_response` / `render` / `head` still win
when returned. Rescue handlers still use `error_response`.

### Default format (`:json` / `:html`)

```ruby
# App-wide (lambda/config/environment.rb)
Belt.configure do |c|
  c.default_format = :json   # default — API first
end

# Per-controller override (inherits down the chain)
class PagesController < ApplicationController
  self.default_format = :html
end
```

| `default_format` | Implicit response (no explicit helper) |
|---|---|
| `:json` (default) | `success_response` from assigns |
| `:html` | `render` template `views/<controller>/<action>.html.erb` (missing → `TemplateNotFound`) |

### Symbol status codes, `head`, `response_status`

```ruby
success_response({ post: post.to_h }, :created)   # 201
error_response("Nope", :unprocessable_entity)     # 422
head :no_content                                  # 204 empty body
head :created                                     # 201 empty body

def create
  @post = Post.create!(...)
  response_status :created   # 201 + implicit assigns body
end
```

Bare integers still work. Symbols match the Rack/Rails names (`:created`, `:not_found`, …).

## 0.3.0

### Pre-Deploy Backups

Belt now runs automated backups before each deploy when configured. No standalone scripts or generators — `belt deploy` owns the entire lifecycle.

**New: Backup Config DSL** — configure backups per environment in `infrastructure/<env>/belt.rb`:

```ruby
Belt.configure do |config|
  config.backups do
    dynamodb :all                    # PITR + on-demand snapshot before deploy
    cognito :users, :pool_config    # Export users + pool config to backup bucket
    s3 :legal_documents             # Sync bucket to backup bucket
    retention snapshots: 90, cognito: 10, s3: 10
  end
end
```

Simple mode: `config.backups = true` enables DynamoDB backups for all tables.

**Backup types supported:**
- **DynamoDB**: Verifies PITR is enabled, creates on-demand snapshots (retained per policy)
- **Cognito**: Paginated user export + pool configuration → versioned backup bucket
- **S3**: Syncs configured buckets to a dedicated backup bucket

**Deploy lifecycle (updated):**
1. Validate
2. Generate route manifests
3. **Run backups** (if configured for this environment)
4. `terraform init`
5. `terraform plan`
6. Confirm apply
7. `terraform apply`

**New CLI flags:**
- `belt deploy prod --skip-backup` — skip backup phase (CI re-runs, etc.)
- `belt deploy prod --backup-only` — run backups without deploying

**TablesCommand** — all generated DynamoDB tables now include PITR and deletion protection by default:

```hcl
point_in_time_recovery {
  enabled = var.enable_pitr  # true by default
}
deletion_protection_enabled = var.deletion_protection  # true in prod, false in dev
```

## 0.2.5

### Table Generation Separation

- Separated table generation from API schema contracts

### Schema DSL

- Added index support to schema DSL for custom GSIs

## 0.1.13

### Generator Extension API

- Gems can now register generators by placing a file at `lib/belt/generators/<name>_generator.rb`.
- Discovered automatically via `Gem.loaded_specs` — no manual registration needed.
- Available as `belt generate <name>` / `belt destroy <name>`.
- Generator contract: `.run(args)` (required), `.destroy(args)` (optional), `.description` (optional).
- Help output includes gem-provided generators under "Gem Generators" section.

## Unreleased

## 0.1.11

### Route DSL

- `resources` / `resource` honor `scope path:` (and nested path scopes).  
  Example: `scope path: "admin", auth: :cognito { resources :users }` → `/admin/users…` with Cognito auth.
- Nested `scope path:` segments stack (`a` then `b` → `a/b`) instead of replacing.
- `scope controller:` is applied to `resources` / `resource` the same way as verb routes.
- Controller inference for multi-segment resource paths joins segments (`/admin/users` → `admin/users`), matching nested-resource convention.

## 0.1.10

### Frontend env map

- Declarative map (`frontend/env.yml` or `.belt/frontend_env.yml`) maps process env names → terraform output names (framework-agnostic: `VITE_*`, `REACT_APP_*`, `NEXT_PUBLIC_*`, etc.)
- `belt deploy frontend <env>` injects mapped vars into `npm run build` process env
- `belt frontend env <env>` smart-merges mapped keys into `frontend/.env` (preserves unmapped keys/comments; missing TF outputs warn and do not clobber)
- No map → previous default: only `VITE_API_URL` ← `api_url`
- `belt server` uses the same map for local process env

## 0.1.4

### Bug fixes

- Accept optional `environment` keyword on terraform commands so `belt destroy environment dev` works (mirrors `belt generate environment`). Short form `belt destroy dev` still works.
- Sanitize app names for S3 bucket names in `belt setup state` (and env/frontend templates): underscores are converted to hyphens so names like `my_app` produce valid buckets (`my-app-terraform-state`)

## 0.1.1

### `belt routes` CLI command

- Added `belt routes` — displays all routes defined in `infrastructure/routes.tf.rb`
- Concise table output with VERB, PATH, CONTROLLER#ACTION (shows GATEWAY/LAMBDA columns when multiple namespaces exist)
- JSON output via `--format json` includes routes array and optional schema models
- Filter routes with `--grep PATTERN` (case-insensitive, matches verb, path, gateway, lambda, controller, or action)
- Generate Ruby route manifest files with `--namespace NAMESPACE` (or `all` for every gateway/lambda)
- `--output-dir DIR` controls where generated files are written (warns if used without `--namespace`)
- Added `Belt.root` — project root detection by walking up to find `infrastructure/routes.tf.rb`, with fallback to `pwd`
- Default output directory for generated routes: `#{Belt.root}/lambda/lib/routes`

### `belt tasks` CLI command

- Added `belt tasks` — lists available rake tasks from the project's Rakefile
- Filter tasks with `--grep PATTERN`
- Show all tasks (including undescribed) with `--all`
- Run rake tasks directly: `belt lambda:build_layer` invokes `bundle exec rake lambda:build_layer`

### Other changes

- Added `Belt::RouteDSL` — full route DSL parser (resources, nested resources, scopes, mounts, schemas)
- Added `Belt::TableInference` — infers DynamoDB table access from Terraform definitions
- Renamed `TerraDispatch` references to `Belt` in templates and DSL entry points
- Removed `activeitem` dependency from generated Gemfile template
- Added Rakefile template to `belt new` scaffolding

## 0.0.7

- Fixed `discover_gem_paths` to use `Gem.loaded_specs` instead of `Gem::Specification.each` — the latter silently returns nothing on Lambda's vendored bundle layout, causing gem controllers/models to not be found

## 0.0.5

- Eliminated regex from `Belt::ActionRouter` — uses pure segment-by-segment string comparison (resolves CodeQL alerts)

## 0.0.4

- Added `Belt::Holster` — Belt's equivalent of Rails Engines. Gems subclass `Belt::Holster` to provide controllers, models, routes, and schema via convention.
- Added `Belt.all_controller_paths`, `Belt.all_models_paths`, `Belt.all_routes_paths`, `Belt.all_schema_paths` aggregation methods
- `Belt::ActionRouter` now searches holster controller paths automatically

## 0.0.3

- Added `Belt::LambdaHandler` — module for Lambda entry points with observability, CORS preflight, JSON parsing, and error wrapping
- Added `Belt::ActionRouter` — request routing to controllers based on route manifests
- Added `Belt::Observability` — global Logger and Metrics facades for access from anywhere in the codebase

## 0.0.2

- Renamed base class to `BeltController::Base` (mirrors `ActionController::Base`)
- Added `BeltController::Base` with callbacks, strong params, CORS, error handling
- Added `ActionController::Parameters` (strong params without Rails)
- Added response helpers and CORS origin resolution
- Bundled dependencies: activeitem, lambda_loadout
