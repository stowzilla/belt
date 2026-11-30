# frozen_string_literal: true

require_relative 'env_resolver'
require_relative 'terraform_command'
require_relative 'gsi_projection'
require_relative '../inflector'

module Belt
  module CLI
    class TablesCommand
      MODULE_DIR = 'infrastructure/modules/app'
      MODELS_DIR = 'lambda/models'
      # Table blocks the drop check compares some other way (see #table_settings).
      DERIVED_BLOCKS = %w[attribute global_secondary_index].freeze

      def self.run(args)
        # Environment argument accepted for backwards compatibility but unused —
        # dynamodb.tf lives in infrastructure/modules/app and uses var.environment.
        EnvResolver.resolve(args)

        # `--force`/`-y` overwrites dynamodb.tf even when the regen would drop a
        # hand-added table or GSI. Without it, an interactive run prompts before
        # clobbering and a quiet (generator) run refuses.
        force = args.intersect?(%w[--force -f --yes -y])

        new(force: force).run
      end

      # Automatically sync dynamodb.tf in the app module.
      # Called by generators after creating/updating model files.
      def self.sync_all_environments
        return unless Dir.exist?(MODELS_DIR)

        new(quiet: true).run
      end

      def initialize(quiet: false, force: false)
        @quiet = quiet
        @force = force
      end

      def run
        return unless validate!

        models = parse_models
        return unless models

        if models.empty?
          puts "No models found in #{MODELS_DIR}/" unless @quiet
          return
        end

        generate_dynamodb_tf(models)
      end

      private

      def validate!
        unless Dir.exist?(MODELS_DIR)
          unless @quiet
            abort "Error: No models directory found at #{MODELS_DIR}/. " \
                  'Run `belt generate model` to create your first model.'
          end
          return false
        end
        return true if Dir.exist?(MODULE_DIR)

        return false if @quiet

        abort "Error: Module directory not found at #{MODULE_DIR}/.\n" \
              'Run `belt new` to create a project with the correct structure.'
      end

      def parse_models
        model_files = Dir.glob(File.join(MODELS_DIR, '*.rb'))
                         .reject { |f| File.basename(f) == 'application_record.rb' }
                         .reject { |f| File.basename(f).start_with?('concerns') }
                         .sort

        model_files.filter_map { |f| parse_model_file(f) }
      rescue GsiProjection::Error => e
        unreadable_model(e.message)
      end

      # A projection the generator can't read must not quietly become ALL — that's
      # the silent revert this option exists to stop. Leave dynamodb.tf alone: abort
      # an explicit run, and skip (don't kill the generator) on an auto-sync.
      def unreadable_model(message)
        abort "Error: #{message}" unless @quiet

        puts "  ⚠ skipped dynamodb.tf — #{message}"
        nil
      end

      # Parse a model file to extract its name and index declarations.
      # Uses lightweight regex parsing — does NOT require loading activeitem or the model.
      def parse_model_file(file_path)
        content = File.read(file_path)

        # Extract class name from `class Foo < ApplicationRecord`
        class_match = content.match(/^class\s+(\w+)\s*<\s*ApplicationRecord/)
        return nil unless class_match

        class_name = class_match[1]
        model_name = Belt::Inflector.underscore(class_name)

        # Extract indexes() declaration
        indexes = extract_indexes(content, file_path)

        # cognito_authenticatable installs a GSI without an indexes() call
        indexes += extract_cognito_indexes(content)

        # Extract belongs_to associations and generate convention indexes
        indexes += extract_belongs_to_indexes(content)

        # Deduplicate by index name
        indexes.uniq! { |idx| idx[:name] }

        { name: model_name, indexes: indexes, ttl: extract_ttl_attribute(content) }
      end

      # `ttl_attribute :expires_at` (Belt::Models::TtlMacro). A symbol is camelCased the
      # way ActiveItem writes it; a string is the DynamoDB attribute name verbatim.
      def extract_ttl_attribute(content)
        match = uncommented(content).match(/^\s*ttl_attribute[\s(]+(?::(\w+)|['"]([^'"]+)['"])/)
        return nil unless match

        match[1] ? Belt::Inflector.camelize_lower(match[1]) : match[2]
      end

      def extract_indexes(content, file_path = nil)
        indexes = []

        # Match the indexes() DSL: indexes('Name' => { partition_key: 'pk' }, ...)
        # This handles the Ruby hash syntax used by ActiveItem
        index_block = content.match(/^\s*indexes\(\s*\n?(.*?)\n?\s*\)/m)
        return indexes unless index_block

        index_content = index_block[1]

        # Parse each index entry: 'IndexName' => { partition_key: 'key', sort_key: 'key' }.
        # The options may hold one nested hash: projection: { include: %w[a b] }.
        index_content.scan(/'([^']+)'\s*=>\s*\{((?:[^{}]|\{[^{}]*\})*)\}/) do |name, opts|
          partition_key = opts.match(/partition_key:\s*'([^']+)'/)&.captures&.first
          sort_key = opts.match(/sort_key:\s*'([^']+)'/)&.captures&.first
          next unless partition_key

          indexes << { name: name, partition_key: partition_key, sort_key: sort_key,
                       projection: model_projection(opts, name, file_path) }
        end

        indexes
      end

      def model_projection(opts, index_name, file_path)
        GsiProjection.from_model_options(opts, index_name)
      rescue GsiProjection::Error => e
        raise GsiProjection::Error, [file_path, e.message].compact.join(': ')
      end

      # `cognito_authenticatable` installs an EmailIndex GSI without the model ever
      # calling indexes() — see Belt::Authentication::CognitoAuthenticatable. The
      # generator has to know that, or the table would be created without the GSI and
      # the first email lookup would fail in production instead of here.
      def extract_cognito_indexes(content)
        declaration = uncommented(content).match(/^\s*cognito_authenticatable\b(.*)$/)
        return [] unless declaration

        options = declaration[1].to_s
        return [] if options.match?(/email_index:\s*false/)

        name = options.match(/email_index:\s*['"]([^'"]+)['"]/)
        [{ name: name ? name[1] : 'EmailIndex', partition_key: 'email', sort_key: nil }]
      end

      # Extract belongs_to declarations and generate convention-based GSI indexes.
      # belongs_to :conversation → ConversationIndex with partition_key: 'conversationId'
      #
      # `index: false` opts out — the model is saying the reverse lookup is covered some
      # other way (its own indexes() entry, usually, under a different key name).
      # Generating one anyway produces a GSI on an attribute that doesn't exist.
      def extract_belongs_to_indexes(content)
        indexes = []

        uncommented(content).scan(/belongs_to\s+:(\w+)([^\n]*)/) do |association_name, options|
          next if options.match?(/index:\s*false/)

          index_name = "#{Belt::Inflector.classify(association_name)}Index"
          partition_key = "#{association_name}Id"

          indexes << { name: index_name, partition_key: partition_key, sort_key: nil }
        end

        indexes
      end

      def uncommented(content)
        content.lines.reject { |line| line.strip.start_with?('#') }.join
      end

      def generate_dynamodb_tf(models)
        dest = File.join(MODULE_DIR, 'dynamodb.tf')
        existing_content = File.exist?(dest) ? File.read(dest) : nil
        new_content = render_dynamodb(models)

        # Skip if content is unchanged
        return if existing_content == new_content

        # Regenerating dynamodb.tf is a full overwrite. Anything hand-added to the
        # file that the generator can't re-derive from the models — a GSI added
        # straight into the .tf, or a table for a model that no longer exists — would
        # silently vanish. Detect that and refuse (quiet) or prompt (interactive)
        # unless --force was passed.
        if existing_content
          dropped = detect_dropped_infrastructure(existing_content, new_content)
          return if dropped.any? && !safe_to_overwrite?(dest, dropped)

          warn_dropped_comments(dest, dropped_comments(existing_content, new_content))
        end

        File.write(dest, new_content)

        if @quiet
          verb = existing_content ? 'update' : 'create'
          puts "  #{verb}  #{dest}"
        else
          puts "  create  #{dest}"
          puts "\n✓ Generated DynamoDB tables for #{models.size} model(s):"
          models.each { |m| puts "    • #{Belt::Inflector.pluralize(m[:name])}" }
          puts "\nRun `belt deploy` to create them."
        end
      end

      # Compare the existing dynamodb.tf against the freshly rendered content and
      # return a list of human-readable descriptions of infrastructure that exists
      # today but wouldn't be regenerated — i.e. would be dropped by the overwrite.
      #
      # We only surface *removals*, since additions and edits are the whole point of
      # re-running the generator. A removal, on the other hand, is usually a mistake:
      # a GSI someone added by hand that the model doesn't declare.
      def detect_dropped_infrastructure(existing_content, new_content)
        dropped = []

        old_tables = table_labels(existing_content)
        new_tables = table_labels(new_content)
        dropped.concat((old_tables - new_tables).map { |label| "table \"#{label}\"" })

        # Only compare GSIs on tables that survive — a dropped table already
        # accounts for its indexes, no need to list them twice.
        (old_tables & new_tables).each do |label|
          old_gsis = gsi_names(existing_content, label)
          new_gsis = gsi_names(new_content, label)
          dropped.concat((old_gsis - new_gsis).map { |gsi| "GSI \"#{gsi}\" on table \"#{label}\"" })
          dropped.concat(reverted_projections(existing_content, new_content, label))
          dropped.concat(dropped_table_settings(existing_content, new_content, label))
        end

        dropped
      end

      # A GSI hand-tuned to KEYS_ONLY or INCLUDE that the regen would put back to ALL.
      # The index survives, so the name check above misses it, but every write to the
      # table starts paying for the full copy again.
      def reverted_projections(existing_content, new_content, label)
        old_types = gsi_projection_types(existing_content, label)
        new_types = gsi_projection_types(new_content, label)

        old_types.filter_map do |gsi, type|
          next if type == 'ALL' || new_types[gsi] != 'ALL'

          "#{type} projection on GSI \"#{gsi}\" on table \"#{label}\" (would become ALL)"
        end
      end

      # GSI name → projection_type for every GSI in the given table's block.
      def gsi_projection_types(content, label)
        block = table_block(content, label)
        return {} unless block

        block.scan(/global_secondary_index\s*\{([^}]*)\}/m).to_h do |(body)|
          [body[/name\s*=\s*"([^"]+)"/, 1], body[/projection_type\s*=\s*"([^"]+)"/, 1]]
        end
      end

      # Nested blocks (`ttl`, `server_side_encryption`, …) and settings (`stream_enabled`,
      # …) a table has today that the regenerated table wouldn't. A hand-added ttl block
      # is the usual one — dropping it turns expiry off and rows quietly pile up.
      def dropped_table_settings(existing_content, new_content, label)
        old_settings = table_settings(table_block(existing_content, label))
        new_settings = table_settings(table_block(new_content, label))

        (old_settings.keys - new_settings.keys).map do |key|
          "#{old_settings[key]} on table \"#{label}\""
        end
      end

      # Map of identity → description for every top-level setting in a table body.
      # `attribute` and `global_secondary_index` are compared separately (GSIs) or are
      # derived from them (attributes), so they're left out here.
      def table_settings(block)
        return {} unless block

        settings = {}
        depth = 0
        block.each_line do |line|
          code = line.sub(/#.*/, '').strip
          if depth.zero?
            if (name = code[/\A(\w+)\s*\{/, 1])
              settings.merge!(block_setting(name, block, line)) unless DERIVED_BLOCKS.include?(name)
            elsif (name = code[/\A(\w+)\s*=/, 1])
              settings[name] = "setting \"#{name}\""
            end
          end
          depth += code.count('{') - code.count('}')
        end
        settings
      end

      def block_setting(name, block, line)
        return { name => "block \"#{name}\"" } unless name == 'ttl'

        body = block[block.index(line)..][/\{(.*?)\}/m, 1].to_s
        attr = body[/attribute_name\s*=\s*"([^"]+)"/, 1]
        { "ttl:#{attr}" => "ttl on \"#{attr}\"" }
      end

      # Hand-written comments can't be re-derived either. They're not infrastructure,
      # so losing them doesn't block the write, but it shouldn't happen silently.
      def dropped_comments(existing_content, new_content)
        # The leading banner is Belt's own and changes between versions — skip it.
        body = existing_content.lines.drop_while { |l| l.strip.empty? || l.lstrip.start_with?('#') }
        body.map(&:strip).select { |l| l.start_with?('#', '//') } -
          new_content.lines.map(&:strip)
      end

      # Resource labels for every aws_dynamodb_table block in the content.
      def table_labels(content)
        content.scan(/resource\s+"aws_dynamodb_table"\s+"([^"]+)"/).flatten
      end

      # GSI names declared inside the given table's resource block.
      def gsi_names(content, label)
        block = table_block(content, label)
        return [] unless block

        block.scan(/global_secondary_index\s*\{[^}]*?name\s*=\s*"([^"]+)"/m).flatten
      end

      # Extract the body of a single aws_dynamodb_table resource block by brace
      # matching, so we can scope GSI lookups to one table.
      def table_block(content, label)
        marker = /resource\s+"aws_dynamodb_table"\s+"#{Regexp.escape(label)}"\s*\{/
        match = content.match(marker)
        return nil unless match

        start = match.end(0)
        depth = 1
        idx = start
        while idx < content.length && depth.positive?
          case content[idx]
          when '{' then depth += 1
          when '}' then depth -= 1
          end
          idx += 1
        end
        content[start...(idx - 1)]
      end

      # Decide whether it's safe to overwrite dynamodb.tf when the regen would drop
      # hand-added infrastructure. Returns true to proceed, false to abort the write.
      def safe_to_overwrite?(dest, dropped)
        return true if @force

        warn_dropped(dest, dropped)

        # A generator auto-sync must never silently destroy custom infra. Refuse and
        # tell the user to resolve it deliberately.
        if @quiet
          puts '  ⚠ skipped dynamodb.tf — would drop hand-added infrastructure ' \
               '(run `belt setup tables` to review)'
          return false
        end

        print "\nOverwrite anyway and drop the above? [y/N] "
        response = $stdin.gets&.strip&.downcase
        return true if %w[y yes].include?(response)

        puts '✗ Aborted. dynamodb.tf left unchanged.'
        puts '  Move the custom definition into a model, or re-run with --force to overwrite.'
        false
      end

      def warn_dropped(dest, dropped)
        puts "\n⚠ Regenerating #{dest} would DROP infrastructure not derived from your models:"
        dropped.each { |d| puts "    • #{d}" }
        puts "\n  This usually means a table, GSI, or setting (e.g. ttl) was added to dynamodb.tf by hand."
        puts '  Belt only tracks what it can read from lambda/models/*.rb (indexes and their'
        puts '  projection:, belongs_to, cognito_authenticatable, ttl_attribute),'
        puts '  so a hand-added definition is invisible to the generator and gets overwritten.'
      end

      def warn_dropped_comments(dest, comments)
        return if comments.empty?

        puts "  ⚠ #{dest}: removed #{comments.size} hand-written comment line(s) " \
             '(the file is regenerated — put notes on the model instead)'
      end

      def render_dynamodb(models)
        blocks = models.map { |m| render_table(m) }
        "# Auto-generated by Belt from model definitions in lambda/models/*.rb\n" \
          "#\n" \
          "# Do NOT edit manually. `belt setup tables` overwrites this whole file from\n" \
          "# your models. Any table or GSI added here by hand (that a model doesn't\n" \
          "# declare) will be DROPPED on the next regeneration, as will ttl blocks and\n" \
          "# comments. Define indexes on the model via indexes(), belongs_to, or\n" \
          "# cognito_authenticatable, and TTL via ttl_attribute, instead.\n\n#{blocks.join("\n\n")}\n"
      end

      def render_table(model)
        name = table_name(model[:name])
        custom_indexes = model[:indexes] || []

        # Collect all custom index attribute names, deduplicating against built-in ones
        builtin_attrs = Set.new(%w[id _recent_pk createdAt])
        extra_attrs = []
        custom_indexes.each do |idx|
          unless builtin_attrs.include?(idx[:partition_key])
            extra_attrs << idx[:partition_key]
            builtin_attrs.add(idx[:partition_key])
          end
          if idx[:sort_key] && !builtin_attrs.include?(idx[:sort_key])
            extra_attrs << idx[:sort_key]
            builtin_attrs.add(idx[:sort_key])
          end
        end

        lines = []
        lines << "resource \"aws_dynamodb_table\" \"#{Belt::Inflector.pluralize(model[:name])}\" {"
        lines << "  name         = \"#{name}\""
        lines << '  billing_mode = "PAY_PER_REQUEST"'
        lines << '  hash_key     = "id"'
        lines << ''
        lines << '  attribute {'
        lines << '    name = "id"'
        lines << '    type = "S"'
        lines << '  }'
        lines << ''
        lines << '  attribute {'
        lines << '    name = "_recent_pk"'
        lines << '    type = "S"'
        lines << '  }'
        lines << ''
        lines << '  attribute {'
        lines << '    name = "createdAt"'
        lines << '    type = "S"'
        lines << '  }'

        extra_attrs.each do |attr|
          lines << ''
          lines << '  attribute {'
          lines << "    name = \"#{attr}\""
          lines << '    type = "S"'
          lines << '  }'
        end

        lines << ''
        lines << '  global_secondary_index {'
        lines << '    name            = "RecentIndex"'
        lines << '    hash_key        = "_recent_pk"'
        lines << '    range_key       = "createdAt"'
        lines << '    projection_type = "ALL"'
        lines << '  }'

        custom_indexes.each do |idx|
          lines << ''
          lines << '  global_secondary_index {'
          lines << "    name            = \"#{idx[:name]}\""
          lines << "    hash_key        = \"#{idx[:partition_key]}\""
          lines << "    range_key       = \"#{idx[:sort_key]}\"" if idx[:sort_key]
          lines.concat(GsiProjection.hcl_lines(idx[:projection]))
          lines << '  }'
        end

        if model[:ttl]
          lines << ''
          lines << '  ttl {'
          lines << "    attribute_name = \"#{model[:ttl]}\""
          lines << '    enabled        = true'
          lines << '  }'
        end

        lines << ''
        lines << '  point_in_time_recovery {'
        lines << '    enabled = var.enable_pitr'
        lines << '  }'
        lines << ''
        lines << '  deletion_protection_enabled = var.deletion_protection'
        lines << ''
        lines << '  tags = {'
        lines << "    Name        = \"#{name}\""
        lines << '    Environment = var.environment'
        lines << '    ManagedBy   = "Terraform"'
        lines << '  }'
        lines << '}'

        lines.join("\n")
      end

      def table_name(model_name)
        # Dasherize to match ActiveItem's table_name_for convention:
        # class_name.underscore.dasherize.pluralize
        "${var.app_name}-${var.environment}-#{Belt::Inflector.pluralize(model_name).tr('_', '-')}"
      end
    end
  end
end
