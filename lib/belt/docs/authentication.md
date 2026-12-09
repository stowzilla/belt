# Authentication

Cognito owns authentication — passwords, MFA, hosted signup, groups. Belt owns the
**record** of the human Cognito authenticated, so your app can answer its own questions
about that person without re-reading JWT claims in every controller.

Declare it on a model and you're done:

```ruby
class User < ApplicationRecord
  cognito_authenticatable
end
```

That one line supplies:

| | |
|---|---|
| Primary key | the Cognito `sub` — resolving the caller is one `GetItem` |
| Attributes | `email`, `name`, `role`, `email_verified`, `last_seen_on` |
| GSI | `EmailIndex`, for finding a person by address |
| Class methods | `.sync_from_claims!`, `.for_sub`, `.for_email` |
| Instance methods | `#admin?`, `#email_verified?`, and `#roles`, `#role?`, `#can?` on `current_user` |

Controllers get `current_user`, `authenticate_user!`, `user_signed_in?`, and
`cognito_admin?` with no `include` and no configuration.

## The table

```hcl
resource "aws_dynamodb_table" "users" {
  name         = "${var.app_name}-${var.environment}-users"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id" # the Cognito sub

  attribute {
    name = "id"
    type = "S"
  }

  attribute {
    name = "email"
    type = "S"
  }

  global_secondary_index {
    name            = "EmailIndex"
    hash_key        = "email"
    projection_type = "ALL"
  }
}
```

Identity attributes are stored snake_case (`email_verified`, not `emailVerified`) so
they read the same in the console, in `dynamodb.tf`, and in a GSI key definition.

Grant the table to every Lambda, not per route. Authenticated requests read it *before*
the action runs, so per-route `tables:` means listing it on every route and 500ing on
whichever one you missed.

## In a controller

```ruby
class ProfilesController < ApplicationController
  before_action :authenticate_user!

  def show
    @profile = current_user
  end
end
```

`authenticate_user!` raises `Belt::Authentication::NotAuthenticated`, which Belt already
maps to **401**. (Your own guards can also halt by calling a response helper, e.g.
`error_response('Forbidden', 403) unless admin?`.)

| Method | |
|---|---|
| `current_user` | the user record (or, with no user model, the person on the token), or nil. Memoized per request |
| `user_signed_in?` | is there a Cognito identity on this request? |
| `authenticate_user!` | `before_action` guard → 401 |
| `cognito_admin?` | does the token carry a staff Cognito group? |
| `cognito_claims` | raw claims, if you really need them |
| `bearer_token` | the raw `Authorization: Bearer` credential |

### No user model

An app that doesn't declare a `cognito_authenticatable` model still gets a
`current_user`: a `Belt::Authentication::TokenUser`, read off the token and saved
nowhere. It answers `id` (the Cognito sub), `email`, `name`, `username`, `admin?` and
`email_verified?`, plus the roles below. So `authenticate_user!` and `user_signed_in?`
work there too. Rendered (`@profile = current_user`) it is those fields and nothing else
from the token.

If your app has a *second* credential scheme — an API key for machine callers, say —
override `skip_cognito_identity?` to declare that such a request is not a human:

```ruby
def skip_cognito_identity?
  agent_request?   # `Authorization: Bearer fp_...`
end
```

Usually unnecessary: a credential that isn't a Cognito ID token yields no claims and
therefore no `current_user`. It matters when a request could be read as both.

## Just-in-time provisioning

There is no signup endpoint to keep in step with Cognito's hosted UI. The first
authenticated request from a user writes the row; later requests only write when
something actually drifted — a name changed in Cognito, a staff group was granted or
revoked, or it's the first sighting today. Steady state is one `GetItem` and no write.

`last_seen_on` is a **date**, not a timestamp, precisely so an active session doesn't
generate a write per request.

To hang your own behaviour off that moment, override the hook:

```ruby
class User < ApplicationRecord
  cognito_authenticatable

  # Runs whenever an identity is resolved from a token.
  def after_cognito_sync
    claim_pending_invitations!
  end
end
```

## Platform staff

`role` is platform-wide: `member` or `admin`. It mirrors a Cognito group on **every**
request, so removing someone from the group locks them out on their very next call.

```ruby
current_user.admin?   # FeatureParity staff — can see across tenants
cognito_admin?        # the grant: does this token carry the group?
```

Per-tenant roles (owner of a project, member of an org) are your domain, not this
concern's. Model them yourself.

Grant staff by hand — Terraform should create the group but not manage its members, so
that a `terraform apply` can't hand out platform-wide read access:

```bash
belt auth grant you@example.com admins -e prod
```

## Roles from Cognito groups

Some apps need no user table at all: a handful of people, each either an admin or
someone with one job. Their role can be a Cognito group and nothing more. The group is
on the token (`cognito:groups`), already verified by the time a controller runs.

```bash
belt g auth --groups admins,fulfillment   # pool + an aws_cognito_user_group each

belt auth grant sam@example.com fulfillment -e dev    # add someone to a group
belt auth revoke sam@example.com admins -e dev        # take them out of one
belt auth list -e dev                                 # every user and their groups
```

A person can be in several groups: `grant` only adds the groups named, `revoke` only
removes the groups named. `--pool NAME` picks a pool when there are several.

### One file for who may do what

```ruby
# lambda/lib/ability.rb
class Ability < Belt::Ability
  role :admin, group: :admins do      # the role "admin" is the group "admins"
    can :manage, :all
  end

  role :fulfillment do                # group defaults to the role's name
    can %i[index show ship buy_label], :orders
    can :stock, :fusion_parts
  end

  signed_in do                        # any signed-in person, role or not
    can :session, :users
  end

  anyone do                           # no sign-in at all
    can :create, :shopify_webhooks
  end
end
```

```ruby
require_relative '../lib/ability'

class ApplicationController < BeltController::Base
  authorize_with Ability
end
```

That line checks every action of every controller under `ApplicationController`
before it runs. An action is a controller's action name; a resource is the
controller's name (`OrdersController` is `:orders`, `Admin::LineItemsController` is
`:line_items`). `:manage` is every action and `:all` is every resource.

- **Closed unless listed.** An action no `can` allows is refused: **401** signed out,
  **403** signed in. A new controller or action stays closed until someone adds it to
  the file.
- **Roles add up.** A person in several groups may do what any one of their roles may.
  There is no `cannot`.
- **Declare the widest role first.** Roles are listed and labelled in the order
  declared.
- **A route API Gateway leaves open** (`auth: :none`) still reaches the check. List it
  under `anyone`, or put `skip_authorization only: %i[create]` in its controller.
- **Nothing is checked without `authorize_with`.** A controller that doesn't inherit
  from the one that declares it is open, exactly as before.

| | |
|---|---|
| `authorize_with Ability` | check every action here and below |
| `skip_authorization only:/except:` | leave actions unchecked |
| `ability_resource :orders` | what the file calls this controller, when the class name won't do |
| `can?(:ship, :orders)` | may the caller? The resource defaults to this controller's |
| `authorize!(:ship, :orders)` | raise unless they may; no arguments asks about the running action |
| `current_roles` | `[:admin, :fulfillment]`, from the token's groups |
| `current_ability` | the caller's `Ability`; `as_json` for a frontend |
| `current_user.roles` | the same roles, on the user |
| `current_user.role?(:admin)` | do they hold this one? |
| `current_user.can?(:ship, :orders)` | may they? Always takes the resource |

`current_user` gives the controller's answers: `current_user.roles` is `current_roles`,
so an app that overrides `current_roles` changes both. They are read when first asked
for, not when `current_user` is resolved, and they are **not saved**: Cognito stays the
one place that says who holds what. Which means only the `current_user` of a request
knows them. A record loaded any other way (`User.find`, a job, the console) has `roles`
of `[]` and a `can?` that is false, and so does every user in an app with no ability
file. Inside `after_cognito_sync` the record isn't wired up yet, so roles read as `[]`
there too. A model that already defines `roles` (or `role?`, `can?`, `cannot?`,
`ability`) keeps its own.

`current_ability.as_json` is what to hand the frontend, so its menus ask the list the
API enforces instead of keeping their own:

```ruby
{ roles: ['fulfillment'], label: 'Fulfillment',
  can: { 'users' => ['session'], 'orders' => %w[index show ship buy_label], 'fusion_parts' => ['stock'] } }
# an admin: can: { 'all' => ['manage'], ... }
```

The class answers the questions a users screen asks: `Ability.roles`,
`Ability.group_for(:admin)`, `Ability.roles_for_groups(groups)`, `Ability.label(roles)`.

A refusal raises `Belt::Authentication::NotAuthorized`, which carries `action`,
`resource` and `roles`. `rescue_from` it to say more than "Forbidden".

`current_roles` reads the token. Override it to get roles some other way, to ask
Cognito for a token that carries no group yet, say.

### One controller, no file

```ruby
class OrdersController < ApplicationController
  require_cognito_group :admins, :fulfillment            # either group
  require_cognito_group :admins, only: %i[destroy]       # takes only:/except:
end
```

| | |
|---|---|
| `require_cognito_group` | class-level guard: **401** signed out, **403** in none of the groups |
| `require_cognito_group!(*groups)` | the same check, for your own `before_action` |
| `cognito_group?(*groups)` | is the caller in any of them? |
| `cognito_groups` | every group on the token |

This names the group in every controller and a controller that forgets the line is
open. Fine for one or two; past that, use the file above.

Two things to know:

- **A token keeps the groups it was issued with.** Adding or removing someone in Cognito
  takes effect when their ID token refreshes (within its lifetime, an hour by default),
  not on their next request. If that gap matters, ask Cognito
  (`admin_list_groups_for_user`) instead of the token.
- **This is separate from `current_user.role`.** `cognito_authenticatable` mirrors one
  thing onto the record: staff or not, from `admin_groups`. Other groups are not
  written to the row, and `current_roles` (so `current_user.roles` too) is read from
  the token, not the record. `current_user.admin?` is the mirrored staff flag;
  `current_user.role?(:admin)` is the ability file's role. Use
  groups *or* your own role attribute for anything else.

Terraform creates the groups and never their members, for the reason given above.

## Configuration

Every setting has a working default. An app whose model is `User` and whose staff group
is `admins` configures nothing.

```ruby
# lambda/config/environment.rb
Belt.configure do |config|
  config.authentication.user_class   = 'Account'  # default: 'User'
  config.authentication.admin_groups = %w[staff]  # default: ['admins'], or ADMIN_COGNITO_GROUPS
  config.authentication.issuer       = '...'      # default: derived from COGNITO_USER_POOL_ID
  config.authentication.client_ids   = %w[...]    # default: COGNITO_CLIENT_ID (comma-separated)
end
```

Macro options:

```ruby
cognito_authenticatable roles: %w[member admin support],
                        default_role: 'member',
                        email_index: 'PeopleEmailIndex' # or false to skip it
```

## Two token shapes

A route can be authenticated either way, and both are handled:

1. **API Gateway Cognito authorizer** — claims arrive pre-verified under
   `requestContext.authorizer.claims`, with every value flattened to a string
   (`"true"`, `"[admins, members]"`).
2. **A raw `Authorization: Bearer <id token>` header**, on a route with no
   authorizer — nothing has checked it, so Belt does.

For case 2 Belt verifies the token itself and returns no claims unless every check
passes:

- signed with RS256 by a key in your pool's JWKS (looked up by `kid`, fetched once per
  Lambda container)
- `exp` present and in the future
- `iss` is your pool
- `token_use` is `id` (an access token carries no email or name)
- `aud` is one of your app client ids

So a token someone made up is not an identity: `current_user` is nil,
`cognito_admin?` is false and `authenticate_user!` answers 401.

The Lambda needs to know the pool and the client to verify against. Add both to the
function's environment (`config/lambda/api.yml`):

```yaml
env_vars:
  COGNITO_USER_POOL_ID: ref(cognito_user_pool_id)
  COGNITO_CLIENT_ID: ref(cognito_client_id)   # comma-separated for several clients
```

and supply the refs in `infrastructure/modules/app/main.tf`:

```hcl
lambda_env_refs = merge(var.lambda_env_refs, {
  cognito_user_pool_id = aws_cognito_user_pool.main.id
  cognito_client_id    = aws_cognito_user_pool_client.main.id
})
```

Without them a header token is never believed — Belt fails closed rather than return
claims it could not verify. Routes declared `auth: :cognito` need neither variable:
the gateway has already done the checking.

`Belt::Authentication::Claims.decode` still parses a token's payload without checking
its signature. It is not an identity check; don't use it as one.

Anything that isn't a Cognito ID token — including your own API key scheme sharing the
same header — reads as "no Cognito identity" rather than an error, so
`current_user` is simply nil.

## See also

- `belt explain models` — ActiveItem
- `belt explain controllers` — `before_action`, response helpers
- `belt generate auth` — create the Cognito user pool
