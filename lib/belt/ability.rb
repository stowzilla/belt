# frozen_string_literal: true

module Belt
  # Who may do what, in one file. An app subclasses it once:
  #
  #   class Ability < Belt::Ability
  #     role :admin, group: :admins do
  #       can :manage, :all
  #     end
  #
  #     role :fulfillment do
  #       can %i[index show ship buy_label], :orders
  #       can :stock, :fusion_parts
  #     end
  #
  #     signed_in do
  #       can :session, :users       # any signed-in person, role or not
  #     end
  #
  #     anyone do
  #       can :create, :webhooks     # no sign-in at all
  #     end
  #   end
  #
  # and switches it on in its ApplicationController (`authorize_with Ability`, see
  # Authentication::Controller). From then on an action nothing here allows is
  # refused: a new route stays closed until someone lists it.
  #
  # A role is a Cognito group. `role :fulfillment` is the group "fulfillment";
  # `group:` names a different one. A person in several groups holds several roles and
  # may do what any one of them may. There is no `cannot`: nothing is allowed until
  # a `can` says so, and with roles adding up a refusal would depend on their order.
  #
  # An action is a controller's action name and a resource is the controller's
  # name (`OrdersController` is `:orders`). `:manage` is every action and `:all` is
  # every resource.
  class Ability
    MANAGE = :manage
    ALL = :all

    # One role: its name, its Cognito group, what to call it, and what it may do.
    Role = Struct.new(:name, :group, :label, :rules)

    # Evaluates a `role`, `signed_in` or `anyone` block.
    class Rules
      attr_reader :rules

      def initialize
        @rules = Hash.new { |hash, resource| hash[resource] = [] }
      end

      # can :show, :orders / can %i[index show], :orders / can :show, %i[orders parts]
      def can(actions, resources)
        actions = Array(actions).map(&:to_sym)
        resources = Array(resources).map(&:to_sym)
        raise ArgumentError, 'can needs an action and a resource' if actions.empty? || resources.empty?

        resources.each { |resource| @rules[resource] |= actions }
      end

      def allow?(action, resource)
        [resource.to_sym, ALL].any? do |key|
          @rules.key?(key) && (@rules[key].include?(MANAGE) || @rules[key].include?(action.to_sym))
        end
      end

      # { 'orders' => %w[index show] }, for handing to a frontend.
      def to_h
        @rules.to_h { |resource, actions| [resource.to_s, actions.map(&:to_s)] }
      end
    end

    class << self
      # Declare a role and what it may do. Roles are kept in the order declared, so
      # declare the one with the most access first: lists and labels follow it.
      def role(name, group: name, label: nil, &block)
        name = name.to_sym
        raise ArgumentError, "role :#{name} is already declared" if role_table.key?(name)

        role_table[name] = Role.new(name, group.to_s, label || default_label(name), evaluate(Rules.new, block))
      end

      # What anyone signed in may do, whether or not they hold a role.
      def signed_in(&block)
        evaluate(signed_in_rules, block)
      end

      # What may be done with no sign-in at all.
      def anyone(&block)
        evaluate(anyone_rules, block)
      end

      # Role names, in the order declared.
      def roles
        role_table.keys
      end

      def role?(name)
        role_table.key?(name.to_s.to_sym)
      end

      # The Cognito group behind a role. KeyError for a role nobody declared.
      def group_for(name)
        role_table.fetch(name.to_s.to_sym).group
      end

      # Every group a role here is behind.
      def groups
        role_table.values.map(&:group)
      end

      # The roles a set of Cognito groups gives, in declared order. Groups no role
      # is behind are ignored.
      def roles_for_groups(groups)
        names = Array(groups).map(&:to_s)
        role_table.values.select { |role| names.include?(role.group) }.map(&:name)
      end

      # "Admin", or "Admin and Fulfillment".
      def label(names)
        known(names).map(&:label).join(' and ')
      end

      # May someone holding these roles do this? Yes if any one of them may, or if
      # any signed-in person may.
      def allowed?(names, action, resource)
        return true if public?(action, resource) || signed_in_rules.allow?(action, resource)

        known(names).any? { |role| role.rules.allow?(action, resource) }
      end

      # May this be done with no sign-in?
      def public?(action, resource)
        anyone_rules.allow?(action, resource)
      end

      # What these roles add up to, as { 'orders' => %w[index show] }. Someone who
      # may do everything is { 'all' => ['manage'] }.
      def permissions(names)
        sets = [anyone_rules, signed_in_rules, *known(names).map(&:rules)].map(&:to_h)
        sets.each_with_object({}) do |set, merged|
          set.each { |resource, actions| merged[resource] = (merged[resource] || []) | actions }
        end
      end

      private

      def role_table
        @role_table ||= {}
      end

      def signed_in_rules
        @signed_in_rules ||= Rules.new
      end

      def anyone_rules
        @anyone_rules ||= Rules.new
      end

      def known(names)
        wanted = Array(names).map { |name| name.to_s.to_sym }
        role_table.values.select { |role| wanted.include?(role.name) }
      end

      def evaluate(rules, block)
        rules.instance_eval(&block) if block
        rules
      end

      def default_label(name)
        name.to_s.tr('_', ' ').capitalize
      end
    end

    attr_reader :roles

    # The ability of one person: the roles they hold, as names. Unknown names are
    # dropped, so `roles` is only ever what this class declares.
    def initialize(roles)
      wanted = Array(roles).map { |role| role.to_s.to_sym }
      @roles = self.class.roles.select { |role| wanted.include?(role) }
    end

    def can?(action, resource)
      self.class.allowed?(roles, action, resource)
    end

    def cannot?(action, resource)
      !can?(action, resource)
    end

    def role?(name)
      roles.include?(name.to_s.to_sym)
    end

    def label
      self.class.label(roles)
    end

    # What to hand a frontend so its menus and buttons ask the same list the API
    # enforces:
    #
    #   { roles: ['fulfillment'], label: 'Fulfillment', can: { 'orders' => ['index', 'show'] } }
    def as_json(*)
      { roles: roles.map(&:to_s), label: label, can: self.class.permissions(roles) }
    end
  end
end
