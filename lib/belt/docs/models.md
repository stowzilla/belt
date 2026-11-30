# Models

Belt uses **ActiveItem** as its ORM for DynamoDB. Models inherit from
`ActiveItem::Base` (typically via an `ApplicationRecord` base class).

## Basic Model

```ruby
class Post < ApplicationRecord
  attr_accessor :id, :user_id, :title, :body, :status, :created_at, :updated_at

  validates :title, presence: true
  validates :status, inclusion: { in: %w[draft published] }, allow_nil: true

  before_create { self.id ||= SecureRandom.uuid }
  before_save { self.updated_at = Time.now.iso8601 }
end
```

## Table Naming

Table names are derived from the environment:
`{APP_NAME}-{ENVIRONMENT}-{pluralized_model}`

Example: app "blog", environment "prod", model "Post" → `blog-prod-posts`

## Schema Definition

Define table structure in `infrastructure/schema.tf.rb`:

```ruby
Belt.application.schema.define do
  model :post do
    partition_key :id, :string
    global_secondary_index :UserIndex, partition_key: :user_id
    global_secondary_index :StatusIndex, partition_key: :status, sort_key: :created_at
  end
end
```

## CRUD Operations

### Create

```ruby
post = Post.create!(title: "Hello", body: "World", user_id: "u-123")
# or
post = Post.new(title: "Hello")
post.save!
```

### Read

```ruby
post = Post.find("post-id-123")           # by primary key
posts = Post.all                           # scan (use sparingly)
posts = Post.where(user_id: "u-123", index: "UserIndex")
post = Post.find_by(user_id: "u-123", index: "UserIndex")  # first match
```

### Update

```ruby
post = Post.find("post-id-123")
post.update(title: "New Title")
# or
post.title = "New Title"
post.save!
```

### Delete

```ruby
post = Post.find("post-id-123")
post.destroy
```

## Query Patterns

### Using Indexes

```ruby
# Query a GSI
Post.where(user_id: "u-123", index: "UserIndex")

# With sort key conditions
Post.where(
  status: "published",
  created_at: { gte: "2024-01-01" },
  index: "StatusIndex"
)
```

### Declaring Indexes

`belt setup tables` writes `infrastructure/modules/app/dynamodb.tf` from your
models. Declare each GSI with `indexes(...)`, using DynamoDB attribute names:

```ruby
class Match < ApplicationRecord
  indexes(
    'PlayerIndex'  => { partition_key: 'playerId', sort_key: 'createdAt' },
    'WarningIndex' => { partition_key: 'warnDue', sort_key: 'warnAt', projection: :keys_only },
    'TurnIndex'    => { partition_key: 'turnDue', projection: { include: %w[warnTurn] } }
  )
end
```

Write lists with brackets (`%w[a b]`, `['a']`), not parentheses: the generator
reads `indexes(...)` as text and stops at the first `)`.

`projection:` picks which attributes DynamoDB copies into the index:

| Value | Terraform | Index holds |
|-------|-----------|-------------|
| omitted or `:all` | `projection_type = "ALL"` | the whole row |
| `:keys_only` | `projection_type = "KEYS_ONLY"` | table key (`id`) + index keys |
| `{ include: %w[a b] }` | `projection_type = "INCLUDE"` + `non_key_attributes` | keys + the listed attributes |

With `ALL`, every write to a row in the index rewrites its index copy, even when
no index key changed. A sparse index that only a sweep reads usually needs keys
only. The catch: a query on a `KEYS_ONLY` or `INCLUDE` index returns records with
just those attributes set. Read anything else with a `find` per hit:

```ruby
Match.where(warn_due: 'Y', index: 'WarningIndex').each do |hit|
  match = Match.find(hit.id)   # GetItem for the full row
end
```

Changing a projection on an existing table makes Terraform delete and rebuild
that GSI. Queries against it fail until the backfill finishes.

`belt generate index` takes the same choice: `--projection keys_only`,
`--projection all` (default), or `--projection include:warnTurn,seatId`.

If `dynamodb.tf` has a projection the models don't declare (a hand edit),
`belt setup tables` won't silently put it back to `ALL`: it asks first, and the
automatic sync after a generator skips the write.

### Count and Existence

```ruby
Post.count                              # total items (scan)
Post.exists?("post-id-123")            # check by primary key
```

## Validations

ActiveItem supports ActiveModel-style validations:

```ruby
validates :title, presence: true
validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }
validates :status, inclusion: { in: %w[active inactive] }
validates :age, numericality: { greater_than: 0 }
```

## Callbacks

```ruby
before_create  { self.id ||= SecureRandom.uuid }
before_save    { self.updated_at = Time.now.iso8601 }
after_create   { notify_subscribers }
before_destroy { cleanup_associations }
```

## Associations (Manual)

DynamoDB doesn't have joins. Model relationships manually:

```ruby
class Post < ApplicationRecord
  def comments
    Comment.where(post_id: id, index: "PostIndex")
  end

  def author
    User.find(user_id)
  end
end
```

## Transactions

```ruby
ActiveItem::Transaction.write do |tx|
  tx.put(post)
  tx.put(comment)
  tx.delete(draft)
end
```

## Time To Live (TTL)

Let DynamoDB expire rows by declaring the TTL attribute on the model:

```ruby
class Session < ApplicationRecord
  ttl_attribute :expires_at   # stored as expiresAt; must hold epoch seconds
end
```

`belt setup tables` emits the matching `ttl { attribute_name = "expiresAt" }` block in
`dynamodb.tf`. A symbol is camelCased the way ActiveItem writes it; pass a string
(`ttl_attribute 'expires_at_epoch'`) to use the DynamoDB attribute name as-is.

Don't add `ttl` (or any other block) to `dynamodb.tf` by hand. The generator overwrites
the whole file from your models. If a regeneration would drop a hand-added table, GSI,
`ttl` or other table setting, `belt setup tables` asks before overwriting, and a
generator's auto-sync skips the file. Comments in the file are lost too (Belt prints a
warning), so put notes on the model.

## Generating Models

```bash
belt generate model post title:string body:text user_id:string
belt generate resource comment body:text author:string post_id:string
```

The resource generator creates model + controller + routes + schema entry.

## See Also

- `belt explain controllers` — using models in controllers
- `belt explain deployment` — how schema becomes infrastructure
- `belt explain queries` — advanced DynamoDB query patterns
