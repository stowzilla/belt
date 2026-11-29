# frozen_string_literal: true

require_relative '../inflector'

module Belt
  module CLI
    # Which attributes a GSI copies from the base table. Shared by `belt setup tables`
    # (reads `projection:` off a model's indexes() entry) and `belt g index`
    # (reads `--projection`), so both write the same Terraform.
    #
    # A projection is nil (the default, ALL) or a hash:
    #   { type: 'KEYS_ONLY' }
    #   { type: 'INCLUDE', non_key_attributes: ['warnTurn'] }
    module GsiProjection
      TYPES = %w[ALL KEYS_ONLY INCLUDE].freeze

      class Error < ArgumentError; end

      module_function

      # The `projection:` value inside one indexes() entry's options, as source text:
      #   projection: :keys_only
      #   projection: { include: %w[warnTurn] }
      # Returns nil when the entry doesn't declare one.
      def from_model_options(opts, index_name)
        return nil unless opts.match?(/\bprojection:/)

        if (match = opts.match(/\bprojection:\s*:?['"]?(\w+)['"]?/))
          return build(match[1], [], index_name)
        end

        if (match = opts.match(/\bprojection:\s*\{\s*include:\s*(%w\[[^\]]*\]|\[[^\]]*\])\s*\}/))
          return build('include', list_items(match[1]), index_name)
        end

        raise Error, "#{index_name}: can't read projection. Use projection: :keys_only, " \
                     ':all, or { include: %w[attrA attrB] }'
      end

      # `--projection keys_only`, `--projection all`, `--projection include:a,b`.
      # Attribute names are camelCased like the CLI's --partition-key/--sort-key.
      def from_cli(value, index_name)
        type, attrs = value.to_s.split(':', 2)
        attrs = attrs.to_s.split(',').map(&:strip).reject(&:empty?)
        build(type, attrs.map { |a| Belt::Inflector.camelize_lower(a) }, index_name)
      end

      def build(type, attrs, index_name)
        type = type.to_s.upcase
        unless TYPES.include?(type)
          raise Error, "#{index_name}: unknown projection #{type.downcase.inspect} " \
                       '(expected keys_only, all, or include)'
        end
        if type == 'INCLUDE' && attrs.empty?
          raise Error, "#{index_name}: an include projection needs at least one attribute"
        end
        raise Error, "#{index_name}: only an include projection takes attributes" if type != 'INCLUDE' && attrs.any?

        return nil if type == 'ALL'

        type == 'INCLUDE' ? { type: type, non_key_attributes: attrs } : { type: type }
      end

      # HCL lines for the projection inside a global_secondary_index block. The blank
      # line keeps `terraform fmt` from realigning the other arguments around the
      # longer `non_key_attributes` name.
      def hcl_lines(projection)
        type = projection ? projection[:type] : 'ALL'
        lines = ["    projection_type = \"#{type}\""]
        if projection && projection[:non_key_attributes]
          attrs = projection[:non_key_attributes].map { |a| "\"#{a}\"" }.join(', ')
          lines << ''
          lines << "    non_key_attributes = [#{attrs}]"
        end
        lines
      end

      def list_items(source)
        if source.start_with?('%w')
          source[3..-2].split
        else
          source[1..-2].scan(/['"]([^'"]+)['"]|:(\w+)/).map { |quoted, sym| quoted || sym }
        end
      end
    end
  end
end
