# frozen_string_literal: true

require 'spec_helper'
require 'belt/cli/tables_command'
require 'tmpdir'
require 'fileutils'

RSpec.describe Belt::CLI::TablesCommand do
  subject(:command) { described_class.new(quiet: true) }

  describe '#table_name (private)' do
    it 'dasherizes single-word model names' do
      result = command.send(:table_name, 'user')
      expect(result).to eq('${var.app_name}-${var.environment}-users')
    end

    it 'dasherizes multi-word model names' do
      result = command.send(:table_name, 'event_coordinator')
      expect(result).to eq('${var.app_name}-${var.environment}-event-coordinators')
    end

    it 'dasherizes triple-word model names' do
      result = command.send(:table_name, 'user_login_history')
      expect(result).to eq('${var.app_name}-${var.environment}-user-login-histories')
    end

    it 'matches ActiveItem table_name_for convention' do
      # ActiveItem: class_name.underscore.dasherize.pluralize
      # Belt: pluralize(underscore(class_name)).tr('_', '-')
      # Both should produce the same result
      model_name = 'event_coordinator'
      belt_result = command.send(:table_name, model_name)
      # ActiveItem would produce: "event-coordinators" as the base
      expect(belt_result).to include('event-coordinators')
      expect(belt_result).not_to include('event_coordinators')
    end

    it 'produces names matching conveyor-belt provider convention' do
      # The terraform-provider-conveyor-belt normalizes table names with:
      #   strings.ReplaceAll(table, "_", "-")
      # Belt must produce DynamoDB table names that use the same convention.
      result = command.send(:table_name, 'blog_post')
      suffix = result.split('}').last
      expect(suffix).to eq('-blog-posts')
    end
  end

  describe 'end-to-end table generation' do
    around do |example|
      Dir.mktmpdir do |dir|
        @project_dir = dir
        FileUtils.mkdir_p(File.join(dir, 'infrastructure/modules/app'))
        FileUtils.mkdir_p(File.join(dir, 'lambda/models'))
        Dir.chdir(dir) { example.run }
      end
    end

    it 'generates dynamodb.tf with hyphenated table names' do
      File.write(File.join(@project_dir, 'lambda/models/order_item.rb'), <<~RUBY)
        class OrderItem < ApplicationRecord
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      # The DynamoDB table name attribute should use hyphens
      expect(tf_content).to include('name         = "${var.app_name}-${var.environment}-order-items"')
      # The Terraform resource label can still use underscores (that's the HCL identifier)
      expect(tf_content).to include('resource "aws_dynamodb_table" "order_items"')
    end

    # cognito_authenticatable installs the GSI without an indexes() call. If the
    # generator didn't know that, the table would ship without EmailIndex and the
    # failure would surface as a broken email lookup in production.
    it 'generates EmailIndex for a cognito_authenticatable model' do
      File.write(File.join(@project_dir, 'lambda/models/user.rb'), <<~RUBY)
        class User < ApplicationRecord
          cognito_authenticatable
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).to include('name            = "EmailIndex"')
      expect(tf_content).to include('hash_key        = "email"')
    end

    it 'honours a custom email index name' do
      File.write(File.join(@project_dir, 'lambda/models/user.rb'), <<~RUBY)
        class User < ApplicationRecord
          cognito_authenticatable email_index: 'PeopleEmailIndex'
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).to include('name            = "PeopleEmailIndex"')
    end

    it 'omits the GSI when the model opts out' do
      File.write(File.join(@project_dir, 'lambda/models/user.rb'), <<~RUBY)
        class User < ApplicationRecord
          cognito_authenticatable email_index: false
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).not_to include('EmailIndex')
    end

    it 'does not add the GSI for a commented-out declaration' do
      File.write(File.join(@project_dir, 'lambda/models/user.rb'), <<~RUBY)
        class User < ApplicationRecord
          # cognito_authenticatable
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).not_to include('EmailIndex')
    end

    it 'generates a convention GSI for belongs_to' do
      File.write(File.join(@project_dir, 'lambda/models/comment.rb'), <<~RUBY)
        class Comment < ApplicationRecord
          belongs_to :post
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).to include('name            = "PostIndex"')
      expect(tf_content).to include('hash_key        = "postId"')
    end

    # `index: false` means the model covers the reverse lookup some other way, usually
    # under a different key name. Generating the convention GSI anyway produces one on
    # an attribute that doesn't exist.
    it 'respects belongs_to index: false' do
      File.write(File.join(@project_dir, 'lambda/models/comment.rb'), <<~RUBY)
        class Comment < ApplicationRecord
          belongs_to :post, index: false
          belongs_to :author, foreign_key: 'author_sub', optional: true, index: false
          indexes('PostIndex' => { partition_key: 'post_id' })
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).not_to include('AuthorIndex')
      expect(tf_content).not_to include('"postId"')
      expect(tf_content).to include('hash_key        = "post_id"')
    end

    it 'emits a ttl block for ttl_attribute' do
      File.write(File.join(@project_dir, 'lambda/models/session.rb'), <<~RUBY)
        class Session < ApplicationRecord
          ttl_attribute :expires_at
        end
      RUBY
      File.write(File.join(@project_dir, 'lambda/models/token.rb'), <<~RUBY)
        class Token < ApplicationRecord
          ttl_attribute 'expires_at_epoch'
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).to include("ttl {\n    attribute_name = \"expiresAt\"\n    enabled        = true\n  }")
      expect(tf_content).to include('attribute_name = "expires_at_epoch"')
    end

    it 'ignores a commented-out ttl_attribute' do
      File.write(File.join(@project_dir, 'lambda/models/session.rb'), <<~RUBY)
        class Session < ApplicationRecord
          # ttl_attribute :expires_at
        end
      RUBY

      described_class.new(quiet: true).run

      tf_content = File.read(File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf'))
      expect(tf_content).not_to include('ttl {')
    end

    context 'when dynamodb.tf has a hand-added ttl block' do
      let(:tf_path) { File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf') }

      before do
        File.write(File.join(@project_dir, 'lambda/models/session.rb'), <<~RUBY)
          class Session < ApplicationRecord
          end
        RUBY
        described_class.new(quiet: true).run
        ttl_block = <<~HCL.gsub(/^/, '  ')
          # expire stale sessions
          ttl {
            attribute_name = "expiresAt"
            enabled        = true
          }

        HCL
        anchor = '  point_in_time_recovery {'
        File.write(tf_path, File.read(tf_path).sub(anchor, "#{ttl_block}#{anchor}"))
      end

      it 'refuses to drop it on a quiet (generator) sync' do
        before = File.read(tf_path)

        expect { described_class.new(quiet: true).run }.to output(/ttl on "expiresAt" on table "sessions"/).to_stdout
        expect(File.read(tf_path)).to eq(before)
      end

      it 'drops it with --force, noting the removed comment' do
        expect { described_class.new(force: true).run }.to output(/removed 1 hand-written comment line/).to_stdout
        expect(File.read(tf_path)).not_to include('ttl {')
      end

      it 'regenerates cleanly once the model declares it' do
        File.write(File.join(@project_dir, 'lambda/models/session.rb'), <<~RUBY)
          class Session < ApplicationRecord
            ttl_attribute :expires_at
          end
        RUBY

        expect { described_class.new(quiet: true).run }.not_to output(/would DROP|skipped/).to_stdout
        expect(File.read(tf_path)).to include('attribute_name = "expiresAt"')
      end

      it 'treats a different ttl attribute as a drop' do
        File.write(File.join(@project_dir, 'lambda/models/session.rb'), <<~RUBY)
          class Session < ApplicationRecord
            ttl_attribute :purge_at
          end
        RUBY

        expect { described_class.new(quiet: true).run }.to output(/ttl on "expiresAt"/).to_stdout
      end
    end

    context 'with a projection on an indexes() entry' do
      let(:tf_path) { File.join(@project_dir, 'infrastructure/modules/app/dynamodb.tf') }

      def write_match_model(options)
        File.write(File.join(@project_dir, 'lambda/models/match.rb'), <<~RUBY)
          class Match < ApplicationRecord
            indexes(
              'WarningIndex' => { partition_key: 'warnDue', sort_key: 'warnAt'#{options} },
              'PlayerIndex' => { partition_key: 'playerId' }
            )
          end
        RUBY
      end

      def gsi(name)
        File.read(tf_path)[/global_secondary_index \{\n    name            = "#{name}".*?\n  \}/m]
      end

      it 'writes KEYS_ONLY for projection: :keys_only' do
        write_match_model(', projection: :keys_only')
        described_class.new(quiet: true).run

        expect(gsi('WarningIndex')).to include('projection_type = "KEYS_ONLY"')
        expect(gsi('PlayerIndex')).to include('projection_type = "ALL"')
      end

      it 'writes INCLUDE and non_key_attributes for projection: { include: [...] }' do
        write_match_model(', projection: { include: %w[warnTurn seatId] }')
        described_class.new(quiet: true).run

        expect(gsi('WarningIndex')).to include('projection_type = "INCLUDE"')
        expect(gsi('WarningIndex')).to include('non_key_attributes = ["warnTurn", "seatId"]')
        expect(gsi('PlayerIndex')).to include('projection_type = "ALL"')
      end

      it 'accepts a bracketed include list' do
        write_match_model(", projection: { include: ['warnTurn'] }")
        described_class.new(quiet: true).run

        expect(gsi('WarningIndex')).to include('non_key_attributes = ["warnTurn"]')
      end

      it 'aborts an explicit run on a projection it cannot read instead of writing ALL' do
        write_match_model(', projection: :everything')

        expect { described_class.new.run }
          .to raise_error(SystemExit)
          .and output(%r{lambda/models/match.rb: WarningIndex: unknown projection "everything"}).to_stderr
        expect(File).not_to exist(tf_path)
      end

      it 'skips the write on a generator sync instead of aborting the generator' do
        write_match_model(', projection: :everything')

        expect { described_class.new(quiet: true).run }
          .to output(/skipped dynamodb.tf — .*unknown projection "everything"/).to_stdout
        expect(File).not_to exist(tf_path)
      end

      context 'when dynamodb.tf has a hand-tuned KEYS_ONLY index' do
        before do
          write_match_model('')
          described_class.new(quiet: true).run
          tuned = gsi('WarningIndex').sub('projection_type = "ALL"', 'projection_type = "KEYS_ONLY"')
          File.write(tf_path, File.read(tf_path).sub(gsi('WarningIndex'), tuned))
        end

        it 'refuses to revert it to ALL on a quiet sync' do
          before = File.read(tf_path)

          expect { described_class.new(quiet: true).run }
            .to output(/KEYS_ONLY projection on GSI "WarningIndex" on table "matches" \(would become ALL\)/).to_stdout
          expect(File.read(tf_path)).to eq(before)
        end

        it 'regenerates cleanly once the model declares it' do
          write_match_model(', projection: :keys_only')

          expect { described_class.new(quiet: true).run }.not_to output(/would DROP|skipped/).to_stdout
          expect(gsi('WarningIndex')).to include('projection_type = "KEYS_ONLY"')
        end
      end
    end
  end
end
