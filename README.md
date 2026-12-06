# Belt

A Rails-inspired framework for building serverless Ruby applications on AWS Lambda.

Belt bundles everything you need to go from zero to production:

- **BeltController** — callbacks, strong parameters, error handling, CORS
- **Belt::LambdaHandler** — Lambda entry point with observability, CORS preflight, error wrapping
- **Belt::ActionRouter** — request routing to controllers from route manifests
- **ActiveItem** — DynamoDB ORM (queries, validations, associations, transactions)
- **Lambda Loadout** — structured logging, CloudWatch metrics (EMF), error alerting

## Installation

Add to your Gemfile:

```ruby
gem "belt"
```

Then:

```bash
bundle install
```

## Quick Start

### 1. Project structure

```
my-app/
├── infrastructure/
│   ├── routes.tf.rb        # Belt provider route definitions
│   └── schema.tf.rb        # DynamoDB table schemas
├── lambda/
│   ├── config/
│   │   └── environment.rb  # App boot file (used by console + Lambda)
│   ├── controllers/
│   │   └── posts_controller.rb
│   ├── models/
│   │   └── post.rb
│   ├── lib/
│   │   └── routes.rb
│   └── api.rb              # Lambda entry point
├── .irbrc                  # Console customization (optional)
├── Gemfile
└── Gemfile.lock
```

### 2. Define a model

```ruby
require "activeitem"

class Post < ActiveItem::Base
  self.primary_key = :id

  attr_accessor :id, :user_id, :title, :body, :created_at

  validates :title, presence: true
  before_create { self.id ||= SecureRandom.uuid }
end
```

### 3. Write a controller

```ruby
require "belt"

class PostsController < BeltController::Base
  before_action :authenticate!

  # Implicit response: assigns become the JSON body
  # → { "posts": [ { "id": "...", "title": "..." }, ... ] }
  def index
    @posts = Post.where(user_id: current_user_id, index: "UserIndex")
  end

  def show
    @post = Post.find(params["id"])
  end

  # Implicit body + non-200 status
  def create
    attrs = params.require(:post).permit(:title, :body).to_h
    @post = Post.create!(attrs.merge(user_id: current_user_id))
    response_status :created
  end

  def destroy
    Post.find(params["id"]).destroy
    head :no_content
  end
end
```


### 4. Lambda entry point

Use `Belt::LambdaHandler` to get automatic observability, CORS preflight handling, and error wrapping:

```ruby
require "belt"

include Belt::LambdaHandler

ROUTER = Belt::ActionRouter.new(routes: Routes::API, gateway: "api")

def execute(path:, body:, event:)
  ROUTER.route(event: event, body: body)
end
```

That's it. `lambda_handler` is automatically your Lambda function handler. It:
- Initializes structured logging and CloudWatch metrics
- Handles OPTIONS preflight requests
- Parses JSON request bodies
- Catches unhandled errors and returns proper CORS-enabled error responses
- Calls your `execute` method for routing

### 5. Configure the Conveyor Belt Terraform provider

The [Conveyor Belt](https://registry.terraform.io/providers/stowzilla/conveyor-belt) Terraform provider (formerly Dispatcher) handles Lambda packaging, API Gateway routing, and IAM permissions.

Add the provider to your Terraform config:

```hcl
terraform {
  required_providers {
    conveyor-belt = {
      source  = "stowzilla/conveyor-belt"
      version = "~> 0.0.1"
    }
  }
}
```

Define routes in `infrastructure/routes.tf.rb`:

```ruby
Belt.application.routes.draw do
  gateway :api do
    resources :posts, only: [:index, :show, :create]
  end
end
```

Define tables in `infrastructure/schema.tf.rb`:

```ruby
Belt.application.schema.define do
  model :post do
    partition_key :id, :string
    global_secondary_index :UserIndex, partition_key: :user_id
  end
end
```

Then deploy:

```bash
terraform init
terraform apply
```

The provider will:
- Package your Ruby code into Lambda functions
- Create API Gateway routes matching your DSL
- Generate IAM policies for DynamoDB table access
- Set up CloudWatch log groups

### Route DSL Keywords

The routes DSL has four keywords that map to infrastructure and code organization:

| Keyword | Purpose | Affects Lambda? |
|---------|---------|-----------------|
| `gateway` | Creates an API Gateway + default Lambda | Yes — sets the default Lambda for all routes inside |
| `function` | Routes to a different Lambda | Yes — overrides the gateway's default |
| `namespace` | Adds path prefix + controller module | No — Rails-like code organization only |
| `scope` | Flexible path/module/auth grouping | No — grouping and shared options only |

**Example combining all four:**

```ruby
Belt.application.routes.draw do
  gateway :api, auth: :cognito do
    resources :posts                    # → lambda: api, path: /posts, controller: posts

    namespace :admin do
      resources :users                  # → lambda: api, path: /admin/users, controller: admin/users
    end

    function :worker do
      resources :jobs                   # → lambda: worker, path: /jobs, controller: jobs

      namespace :internal do
        resources :tasks                # → lambda: worker, path: /internal/tasks, controller: internal/tasks
      end
    end

    scope path: 'v2', module: 'legacy' do
      resources :widgets                # → lambda: api, path: /v2/widgets, controller: legacy/widgets
    end
  end
end
```

**Key point:** `namespace` and `scope` are purely organizational — they affect URL paths and controller module resolution but never change which Lambda handles the request. Use `function` when you need routes to go to a different Lambda.

**Per-route throttling:** any route, `resources`, `scope`, `namespace`, `function` or the `gateway` itself accepts `throttle: { rate:, burst: }` (steady-state requests per second plus the burst the token bucket absorbs). Routes inherit it from the nearest enclosing block; `throttle: false` opts a route out. `belt routes -f json` emits it and the conveyor-belt provider (0.0.20+) applies it as API Gateway stage method settings. A route-level `throttle` (including one inherited from the gateway) wins over the serving Lambda's `throttle:` in `config/lambda/<fn>.yml`, which in turn wins over the provider's stage-level `throttle` block. The limit is per route for all callers together, not per caller; `belt explain routing` has a WAF rate-rule recipe for per-IP limits.

```ruby
gateway :api, auth: :none, throttle: { rate: 50, burst: 100 } do
  post '/connect/chat', to: 'chat#create', throttle: { rate: 2, burst: 5 }
  resources :leads, only: [:create], throttle: { rate: 1, burst: 3 }
  get '/health', to: 'health#show', throttle: false
end
```

### Nested Resource DSL

Inside a `resources` block, you can use Rails-like `member`, `collection`, `scope`, and singular `resource` for DRYer route definitions:

```ruby
Belt.application.routes.draw do
  gateway :api do
    resources :projects do
      # Singular nested resource
      resource :billing, only: [:show], tables: [:memberships]
      resource :token_usage, only: [:show]

      # Member routes (include /:id/)
      resources :webhooks do
        member do
          post :test                    # → POST /projects/:project_id/webhooks/:webhook_id/test
        end
      end

      # Collection routes (no /:id/)
      resources :surfaces do
        collection do
          get :teams                    # → GET /projects/:project_id/surfaces/teams
        end
        member do
          put :assign                   # → PUT /projects/:project_id/surfaces/:surface_id/assign
        end
      end

      # Scope groups routes with shared options
      scope path: 'billing', controller: :billing, tables: [:memberships] do
        get '/', action: :show          # → GET /projects/:project_id/billing
        post :checkout                  # → POST /projects/:project_id/billing/checkout
        post :subscribe
        post :cancel
      end
    end
  end
end
```

**Key features:**
- **Action inference**: `:checkout` means both path segment and action name
- **Controller inheritance**: `member` and `collection` inherit parent resource's controller
- **Scope in nested context**: Group routes with shared path prefix, controller, tables, or auth
- **Singular `resource`**: For nested resources without an `:id` (billing, profile, etc.)

## Authentication

Cognito owns authentication. Belt owns the record of the human it authenticated:

```ruby
class User < ApplicationRecord
  cognito_authenticatable
end
```

One line supplies the Cognito `sub` as primary key, the identity attributes
(`email`, `name`, `role`, `email_verified`, `last_seen_on`), an `EmailIndex` GSI,
just-in-time provisioning from a token, and `#admin?` for platform staff. Your model is
left holding only your own domain.

Controllers get it for free — no `include`, no configuration:

```ruby
class ProfilesController < ApplicationController
  before_action :authenticate_user!

  def show
    @profile = current_user
  end
end
```

| | |
|---|---|
| `current_user` | the user record, or nil. Memoized per request |
| `user_signed_in?` | is there a Cognito identity on this request? |
| `authenticate_user!` | `before_action` guard → 401 |
| `cognito_admin?` | does the token carry a staff Cognito group? |

`belt generate auth` creates the user pool *and* scaffolds the model and its table.
Full details — configuration, the `after_cognito_sync` hook, platform staff, and how
both token shapes are handled — in `belt explain authentication`.

Upgrading an existing app to Cognito auth? See [UPGRADING.md](UPGRADING.md).

## BeltController Features

### Callbacks

```ruby
class AdminController < BeltController::Base
  before_action :authenticate!
  before_action :require_admin!, except: [:health]
  skip_before_action :authenticate!, only: [:health]
end
```

### Strong Parameters

```ruby
params.require(:user).permit(:name, :email, address: [:street, :city])
```

### Error Handling

```ruby
class ApiController < BeltController::Base
  rescue_from MyCustomError, with: :handle_custom

  private

  def handle_custom(exception, _context = {})
    error_response(exception.message, 422)
  end
end
```

### Response Helpers

```ruby
success_response({ id: "123", name: "Example" })       # 200 JSON with CORS
success_response({ id: "123" }, :created)               # 201 Created (symbol or int)
error_response("Not found", :not_found)                 # 404 JSON error
error_response("Nope", :unprocessable_entity)           # 422
html_response("<h1>Hello</h1>")                         # 200 HTML with CORS
head :no_content                                        # 204 empty body
head :created                                           # 201 empty body
```

### Default format (API vs HTML)

```ruby
# App-wide — typically in lambda/config/environment.rb
Belt.configure do |config|
  config.default_format = :json   # default
end

# Per-controller override
class PagesController < ApplicationController
  self.default_format = :html
end
```

- **`:json`** (default): action assigns → `success_response({ posts: [...] })`
- **`:html`**: action assigns stay on the controller; Belt implicitly `render`s
  `views/<controller>/<action>.html.erb`. Missing template raises `Belt::TemplateNotFound`
  (no silent JSON fallback).
- Explicit helpers always win: `success_response`, `error_response`, `html_response`,
  `render`, `head`.

### Non-200 with implicit assigns

```ruby
def create
  @post = Post.create!(...)
  response_status :created   # → 201 + { post: {...} }
end
```

## Controller Discovery

Belt discovers controllers from the app's namespace module first, then searches `Belt.all_controller_paths` — which includes app-defined paths. No registration needed.

## Belt::Observability

Belt provides global `Belt::Observability::Logger` and `Belt::Observability::Metrics` facades that are set automatically by `Belt::LambdaHandler`. Access them from anywhere:

```ruby
Belt::Observability::Logger.info("Something happened", user_id: "123")
Belt::Observability::Metrics.track_event("OrderCreated", model: "Order")
```

## Environment Variables

| Variable | Purpose |
|----------|---------|
| `ENVIRONMENT` | Outside Lambda, `dev*`, `local`, `test` get verbose error responses |
| `BELT_VERBOSE_ERRORS` | `true` = verbose error responses on a deployed stack (off by default); `false` = off everywhere |
| `BELT_METRICS_NAMESPACE` | CloudWatch metrics namespace (default: `Belt`) |
| `ACTION` | Service name for logging (falls back to function name) |
| `ERROR_NOTIFICATION_TOPIC_ARN` | SNS topic for error alerts |
| `CORS_ALLOWED_ORIGINS` | Comma-separated origins (overrides domain vars) |
| `CUSTOMER_APP_DOMAIN` | Primary app domain for CORS |
| `OPS_APP_DOMAIN` | Internal tools domain for CORS |

## CLI

Belt includes a command-line interface for project management.

### `belt console` (alias: `belt c`)

Start an interactive Ruby console with your app loaded. Belt uses convention over configuration:

1. Loads `lambda/config/environment.rb` (your app's boot file — AWS setup, models, libs)
2. Starts IRB with `reload!` available
3. Reads `.irbrc` from the project root (console-specific customization)

```bash
belt console           # uses BELT_ENV or defaults to 'dev'
belt c prod            # specify environment explicitly
belt c dev02 --run "Customer.first"  # runner mode (execute and exit)
```

A production safety prompt is shown when the environment is `prod`.

### `belt routes`

Display route definitions from your `infrastructure/routes.tf.rb`. This is the primary way to inspect what endpoints your app exposes.

```bash
belt routes
```

Output (single namespace):

```
VERB    PATH                   CONTROLLER#ACTION
------------------------------------------------------------------
GET     /posts                 posts#index
GET     /posts/{post_id}       posts#show
POST    /posts                 posts#create
DELETE  /posts/{post_id}       posts#destroy
```

When multiple namespaces (API Gateways) exist, GATEWAY and LAMBDA columns are added automatically:

```
VERB    PATH              GATEWAY  LAMBDA  CONTROLLER#ACTION
---------------------------------------------------------------
GET     /posts            blog     blog    posts#index
POST    /posts            blog     blog    posts#create
GET     /posts            ops      ops     posts#index
POST    /posts            ops      ops     posts#create
```

#### Options

| Flag | Description |
|------|-------------|
| `-g, --grep PATTERN` | Filter routes matching pattern (case-insensitive, matches verb, path, gateway, lambda, controller, or action) |
| `-f, --format FORMAT` | Output format: `concise` (default) or `json` |
| `--namespace NAMESPACE` | Generate Ruby route files for NAMESPACE (or "all") |
| `--output-dir DIR` | Output directory for generated Ruby files (default: `lambda/lib/routes/`) |
| `--schema FILE` | Path to `schema.tf.rb` for model definitions (default: same directory as routes file) |
| `--tables-file FILE` | Path to Terraform file with `aws_dynamodb_table` resources for table inference |
| `-h, --help` | Show help |

#### Examples

```bash
# Filter routes by pattern
belt routes -g posts

# JSON output (for tooling/CI)
belt routes -f json

# Generate Ruby route constant for the "api" namespace
belt routes --namespace api

# Generate to a custom directory
belt routes --namespace api --output-dir lib/routes

# Include schema models in JSON output
belt routes -f json --schema infrastructure/schema.tf.rb

# Infer DynamoDB table access from Terraform
belt routes -f json --tables-file infrastructure/main.tf
```

#### JSON Output

With `--format json`, the output includes a `routes` array and optionally a `models` array (when a schema file is found):

```json
{
  "routes": [
    {
      "name": "posts",
      "verb": "GET",
      "path": "/posts",
      "gateway": "api",
      "lambda": "api",
      "controller": "posts",
      "action": "index",
      "auth": "cognito",
      "tables": ["posts"],
      "request_model": "",
      "response_model": ""
    }
  ],
  "models": [
    {
      "name": "CreatePost",
      "kind": "request",
      "description": "Request model: CreatePost",
      "properties": {
        "title": { "type": "string" },
        "body": { "type": "string" }
      },
      "required": ["title"]
    }
  ]
}
```

#### Ruby Output

With `--namespace NAMESPACE`, Belt generates a frozen Ruby constant file at `lambda/lib/routes/<namespace>_routes.rb`:

```ruby
# frozen_string_literal: true

# Auto-generated by: belt routes --namespace api
# Do not edit manually

module Routes
  API = [
    {
      verb: "GET",
      path: "/posts",
      gateway: "api",
      lambda: "api",
      controller: "posts",
      action: "index",
      auth: "cognito",
      tables: ["posts"]
    }
  ].freeze
end
```

This is used by `Belt::ActionRouter` at runtime for request routing.

#### Route File Location

The command expects `infrastructure/routes.tf.rb` in the current working directory. Routes are defined using the same DSL as the Belt Terraform provider:

```ruby
Belt.application.routes.draw do
  gateway :api do
    resources :posts, only: [:index, :show, :create, :destroy]
    resource :profile, only: [:show, :update]
    get "health", action: :health
  end
end
```

#### Table Inference

When `--tables-file` is provided, Belt parses `aws_dynamodb_table` resource blocks from your Terraform files and infers which tables each route accesses based on the resource name in the route path. Routes can also declare tables explicitly in the DSL via `tables: [:posts, :comments]`.

## Backups

Belt integrates automated pre-deploy backups directly into the deploy lifecycle. No standalone scripts, no generators — `belt deploy` handles everything.

### Quick Start Guide

This walks you through enabling backups for an existing Belt app from scratch.

#### Step 1: Create a backup config

Create `infrastructure/<env>/belt.rb` in your environment directory (e.g. `infrastructure/prod/belt.rb`):

```ruby
# infrastructure/prod/belt.rb
Belt.configure do |config|
  config.backups do
    dynamodb :all
    retention snapshots: 90
  end
end
```

That's the minimum — every DynamoDB table in this environment will get an on-demand snapshot before each deploy, retained for 90 days. PITR (point-in-time recovery) will be verified as enabled.

#### Step 2: Deploy

```bash
belt deploy prod
```

Output:

```
━━━ pre-deploy backup ━━━
  📦 Creating backup bucket: my-app-backups-prod
  ✅ Backup bucket created and secured
  🔍 Verifying PITR: my-app-prod-posts → enabled ✓
  📸 Snapshot: my-app-prod-posts → my-app-prod-posts-20260723-170000 ✓
  🧹 Cleanup: 0 expired snapshots removed

━━━ terraform init ━━━
...
```

The backup bucket is created automatically on first run (versioned, public access blocked). Subsequent deploys reuse it.

#### Step 3: Add more backup types (optional)

As your app grows, add Cognito and S3 backups:

```ruby
# infrastructure/prod/belt.rb
Belt.configure do |config|
  config.backups do
    dynamodb :all                    # On-demand snapshots + PITR verification
    cognito :users, :pool_config    # Export user list + pool settings to S3
    s3 :legal_documents             # Sync bucket contents to backup bucket
    retention snapshots: 90, cognito: 10, s3: 10
  end
end
```

| Backup type | What it does | Retention default |
|-------------|-------------|-------------------|
| `dynamodb :all` | PITR check + on-demand snapshot per table | 90 days |
| `dynamodb :posts, :users` | Same, but only named tables | 90 days |
| `cognito :users` | Paginated user export → JSON in backup bucket | 10 copies |
| `cognito :pool_config` | Pool configuration export → JSON | 10 copies |
| `s3 :bucket_name` | Full sync to backup bucket | 10 copies |

#### Step 4: Keep dev lightweight

Don't configure backups for dev environments — just omit the file or the backups block:

```ruby
# infrastructure/dev01/belt.rb
Belt.configure do |config|
  # No backups block = no backups run during deploy
end
```

Or simply don't create `infrastructure/dev01/belt.rb` at all.

### Simple mode

If you only need DynamoDB backups with all defaults:

```ruby
# infrastructure/prod/belt.rb
Belt.configure do |config|
  config.backups = true
end
```

This enables DynamoDB snapshots for all tables with 90-day retention.

### After-deploy hooks

Run shell commands after a successful `belt deploy <env>` (or `--rebuild`) from the same file:

```ruby
# infrastructure/prod/belt.rb
Belt.configure do |config|
  config.after_deploy "brainiac fizzy deployed my-app" unless ENV["CI"]
end
```

Commands run in order from the project root with `BELT_ENV=<env>`. They are skipped if the apply isn't confirmed or migrations fail, and a failing hook only prints a warning; it never changes the deploy's exit status.

### CLI Flags

| Flag | Description |
|------|-------------|
| `--skip-backup` | Skip backup phase (useful for CI re-runs) |
| `--backup-only` | Run backups without deploying |

```bash
# Normal deploy (runs backups first if configured)
belt deploy prod

# Skip backups this time
belt deploy prod --skip-backup

# Just create a recovery point, don't deploy
belt deploy prod --backup-only
```

### DynamoDB Protection Defaults

All DynamoDB tables generated by Belt include safety defaults:

```hcl
point_in_time_recovery {
  enabled = var.enable_pitr  # true by default
}
deletion_protection_enabled = var.deletion_protection  # true in prod, false in dev
```

These are set via Terraform variables in each environment's `terraform.tfvars`. PITR gives you 35 days of continuous recovery regardless of the snapshot schedule.

### How It Works

1. **Backup bucket** — Belt creates `<app-name>-backups-<env>` on first run (versioned, public access blocked)
2. **Table discovery** — Table names are read from `terraform output` (requires at least one prior successful deploy)
3. **DynamoDB** — Verifies PITR is enabled, then creates an on-demand backup named `<table>-<timestamp>`
4. **Cognito** — Uses `list-users` (paginated) and `describe-user-pool` to export JSON to the backup bucket
5. **S3** — Runs `aws s3 sync` from source bucket to `s3://<backup-bucket>/s3/<bucket-name>/<timestamp>/`
6. **Cleanup** — Removes snapshots/copies older than the configured retention

### First Deploy Note

The backup phase reads table names from Terraform outputs. On a brand-new environment that has never been deployed, there are no outputs yet — Belt will warn and skip the backup phase gracefully. After the first successful deploy, backups run normally on subsequent deploys.

## Data Seeding

Two ways to get realistic data into an environment without hand-crafting rows.

### `belt db:copy` — copy data between environments

```bash
belt db:copy prod dev            # copy prod's DynamoDB data into dev
belt db:copy prod dev --force    # overwrite dev tables even if non-empty
```

Matches tables by name after stripping each environment's `<app>-<env>-` prefix. Destination tables that already have data are skipped by default (safe to re-run). AWS profiles are resolved per-environment from `infrastructure/<env>/belt.rb`, or overridden with `--from-profile` / `--to-profile` — useful when source and destination live in different AWS accounts (e.g. prod vs. dev).

### `belt db:seed` — Rails-style seed file

```bash
belt db:seed              # seeds dev, or $BELT_ENV if set
belt db:seed dev01
```

Loads `config/seeds.rb` in the same booted context `belt console` uses — models are available, targeting the resolved environment's tables:

```ruby
# config/seeds.rb
post = Post.create!(title: "Hello, world", body: "Seeded post")
puts "Created post: #{post.id}"
```

Refuses to run against an environment that already has data (pass `--force` to override). `belt new` scaffolds a starter `config/seeds.rb`. See `belt explain data_seeding` for details.

### `belt db:migrate` — data migrations

For changes to rows that already exist (backfilling an attribute, populating a new GSI for old records), add a migration to `db/migrate/`:

```ruby
# db/migrate/20261030120000_index_usernames.rb
class IndexUsernames < Belt::Migration
  def up
    PoshNosh::MatchStore.new.index_usernames!
  end
end
```

`belt deploy <env>` runs pending migrations after terraform apply, once per environment (nested envs included). Applied versions are recorded in SSM under `/belt/<app>/<env>/schema_migrations/`.

```bash
belt db:migrate dev01            # run pending migrations by hand
belt db:migrate:status prod      # which have run
belt deploy dev --skip-migrations
```

Migrations must be idempotent and batch-safe. See `belt explain migrations`.

## Testing

Belt ships an in-process **end-to-end harness** that drives the real router — no AWS, no HTTP server, no browser. It's the tier between controller unit tests (dispatch an action directly, never touch routing) and full cloud e2e (needs a deployed stack).

Opt-in — it is **not** loaded by `require 'belt'`, so it never ships in the production Lambda path:

```ruby
require "belt"
require "belt/testing"
```

The harness builds a synthetic API Gateway event and routes it through the real `Belt::ActionRouter`, exactly as API Gateway delivers it: the router finds the route, extracts path params, instantiates the real controller, and runs the real `before_action` chain. Router, controllers, models, validations, and authorization are **real**; DynamoDB (e.g. DynamoDB Local), Cognito (a claims hash), and external services stay seams you wire in your own test boot.

```ruby
# e2e_helper.rb — after booting your app (ENV, require 'belt', models, controllers, DynamoDB Local)
router = Belt::ActionRouter.new(
  routes:  Belt::Testing::E2E.manifest_from_belt_routes(app_root: APP_ROOT),
  gateway: "api"
)
Belt::Testing::E2E.client = Belt::Testing::E2E::Client.new(router: router)
```

```ruby
class ProjectsE2ETest < Minitest::Test
  include Belt::Testing::E2E::Helpers

  def test_creates_a_project
    res = api_post("/projects", body: { slug: "alpha" }, claims: cognito_claims(groups: "admins"))
    assert_equal 201, res.status
    assert_equal "alpha", res["project"]["slug"]
  end

  def test_rejects_anonymous
    assert_equal 401, api_get("/projects").status
  end
end
```

`api_get` / `api_post` / `api_put` / `api_patch` / `api_delete` (and `api_request`) accept `body:`, `claims:`, `token:`, `headers:`, and `query:`. The returned `Response` exposes `status`, `headers`, `body`, `json`, `ok?`, and `[]` (a top-level key from the parsed JSON body). Full details — the real-vs-seamed boundary, per-test clients, and keeping the tier out of your normal suite — in `belt explain testing`.

## Plugins

Belt is designed to stay lean. Optional capabilities ship as **separate gems** that plug into the CLI and runtime the same way Rails engines and generators do.

### Official / example plugins

| Gem | Purpose | Status |
|-----|---------|--------|
| [`belt-messaging`](https://github.com/stowzilla/belt-messaging) | Two-way SMS via AWS End User Messaging (Pinpoint) | Early (not production-hardened) |
| [`belt-pay`](https://github.com/stowzilla/belt-pay) | Stripe payments & subscriptions | Early (not production-hardened) |

Install a plugin in a Belt app:

```ruby
# Gemfile
gem "belt-messaging"
# gem "belt-pay"
```

```bash
bundle install
belt generate messaging   # or: belt g pay
belt generate --help      # lists built-ins + gem generators
```

### How plugins register

No central registry file, no initializer hook. Belt discovers generators by scanning loaded gems:

1. Gem is in the app `Gemfile` and bundled
2. Gem ships a file at `lib/belt/generators/<name>_generator.rb`
3. Class lives in `Belt::Generators`, named `<Name>Generator`
4. Implements `.run(args)` (required), `.destroy(args)` and `.description` (optional)

That is the whole contract. After `bundle install`, `belt generate <name>` and `belt destroy <name>` just work.

Plugins can also add a top-level command: a file at `lib/belt/commands/<name>_command.rb` defining `Belt::Commands::<Name>Command.run(args)` becomes `belt <name> ...` and shows up under "Plugin Commands" in `belt --help`. Optional `.description` and `.standalone?` (run outside a project). Built-in commands win on a name clash. See `Belt::CLI::CommandRegistry` and `belt explain plugins`.

See `Belt::CLI::GeneratorRegistry` and the CHANGELOG entry for **0.1.13 Generator Extension API**.

### Plugin layout (canonical)

```
belt-messaging/
├── belt-messaging.gemspec
├── lib/
│   ├── belt-messaging.rb              # require entrypoint
│   └── belt/
│       ├── messaging.rb               # Belt::Messaging API
│       ├── messaging/
│       │   ├── configuration.rb
│       │   ├── version.rb
│       │   ├── controllers/           # default controllers (optional)
│       │   └── templates/             # ERB templates for the generator
│       │       ├── terraform/
│       │       ├── lambda/
│       │       ├── config/
│       │       └── controllers/
│       └── generators/
│           └── messaging_generator.rb # ← auto-discovered
└── spec/
```

**Runtime code stays in the gem.** Generators copy only what the host app must own (Terraform modules, Lambda entrypoints, optional controller overrides). Prefer gem defaults + `belt g <plugin> --controllers` over dumping everything into the app (same idea as `rails g devise:views`).

### Creating a new plugin

Scaffold a ready-to-fill gem (Rails-style `plugin new`):

```bash
belt plugin new notifications
# → ./belt-notifications/

belt plugin new pay --path ~/Code --summary "Stripe payments for Belt"
# → ~/Code/belt-pay/
```

Then:

```bash
cd belt-notifications
bundle install
# implement lib/belt/notifications/* and the generator
```

Point a Belt app at it while developing:

```ruby
# In the app Gemfile
gem "belt-notifications", path: "../belt-notifications"
```

```bash
bundle install
belt generate notifications
```

When packaging Lambdas, `belt deploy` vendors path gems into `vendor/cache` so conveyor-belt can package them.

### Generator checklist (for humans and agents)

A solid plugin generator typically:

1. **Terraform module** → `infrastructure/modules/<name>/` (`main.tf`, `variables.tf`, `outputs.tf`)
2. **Lambda config** → `config/lambda/<name>.yml` (timeout, memory, env, triggers)
3. **Lambda entrypoint** → `lambda/<name>.rb` using `Belt::LambdaHandler`
4. **Routes / schema** → inject into `config/routes.tf.rb` or `infrastructure/schema.tf.rb` when needed
5. **Optional overrides** → `--controllers` flag for app-local subclasses
6. **Destroy path** → `belt destroy <name>` removes what generate created
7. **Help text** → `.description` + `--help` explaining what was installed and next steps

Copy from `belt-messaging` or `belt-pay` rather than inventing a new structure.

## Contributing

Bug reports and pull requests are welcome on [GitHub](https://github.com/stowzilla/belt).

### Development setup

```bash
git clone https://github.com/stowzilla/belt.git
cd belt
bundle install
bundle exec rspec
bundle exec rubocop
```

### Guidelines

1. **Branch from `master`** — open a PR against `master`
2. **Keep changes focused** — one concern per PR when practical
3. **Follow existing patterns** — look at neighboring files and `lib/belt/cli/` before inventing new ones
4. **Tests + lint** — run `bundle exec rspec` and `bundle exec rubocop` before opening (or updating) a PR. CI requires both (plus `bundler-audit`); failing checks block merge on `master`
5. **Changelog** — note user-facing changes in `CHANGELOG.md` under the next version / Unreleased
6. **No secrets** — never commit AWS keys, tokens, or real account IDs

### Project layout (for contributors)

| Path | What lives there |
|------|------------------|
| `lib/belt.rb` | Public require entry |
| `lib/belt/` | Framework core (controller, router, handler, observability) |
| `lib/belt/cli/` | CLI commands (`new`, `generate`, `deploy`, `plugin`, …) |
| `lib/belt_controller/` | `BeltController::Base` |
| `lib/templates/` | ERB templates for `belt new`, generators, plugin scaffold |
| `exe/belt` | CLI executable |
| `spec/` | RSpec suite |
| `AGENTS.md` | Agent-oriented map of this gem (layout, CLI, plugin contract) |

AI / coding agents: start with **[AGENTS.md](AGENTS.md)**. Belt apps and plugins scaffolded by the CLI get their own `AGENTS.md` as well (`belt new`, `belt plugin new`).

### Local gem development against an app

```ruby
# In a Belt app's Gemfile
gem "belt", path: "../belt"
```

`belt deploy` detects `path:` gems and materializes them into `vendor/cache` for Lambda packaging so you can iterate without publishing a gem for every try.

### Contributing a plugin

Plugins are separate repositories (not vendored into this repo). To add a new first-class capability:

1. `belt plugin new <name>` (or copy `belt-messaging` / `belt-pay`)
2. Implement the runtime API + generator contract above
3. Document install steps in the plugin README (`gem …` → `belt generate …`)
4. Open a PR on the plugin repo; optionally link it from this README's plugin table

Questions about plugin design or core changes: open a GitHub issue or discuss in the project Discord.

## License

MIT
