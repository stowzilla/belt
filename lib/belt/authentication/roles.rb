# frozen_string_literal: true

module Belt
  module Authentication
    # What `current_user` knows about its roles:
    #
    #   current_user.roles                 # [:admin, :fulfillment]
    #   current_user.role?(:admin)
    #   current_user.can?(:ship, :orders)
    #
    # The answers are the controller's (`current_roles`, `current_ability`), so they
    # come from the app's ability file (Belt::Ability) and from wherever the app reads
    # roles: the token's Cognito groups unless it overrides `current_roles`. Nothing
    # is stored on the user. Cognito stays the one place that says who holds what.
    #
    # Only the user a controller hands out as `current_user` knows them. A record
    # loaded any other way (`User.find`, a job, the console) has no request to ask and
    # holds no roles: `roles` is [] and `can?` is false. So is every user in an app
    # with no ability file.
    module Roles
      # The readers a model gets. One it already defines under the same name is kept
      # (see ModelMacro#cognito_authenticatable).
      READERS = %i[ability roles role? can? cannot?].freeze

      # Where to ask for this user's ability: a block the controller gives, run on
      # the first question and not before, so resolving `current_user` costs nothing
      # extra. Deliberately not a writer (`ability=`): ActiveItem takes every `name=`
      # method on a model for an attribute and would try to save it.
      def with_ability_from(&source)
        @belt_ability_source = source
        self
      end

      # The Belt::Ability of this user on this request, or nil: no request behind
      # the user, or no ability file.
      def ability
        @belt_ability_source&.call
      end

      # Role names as the ability file declares them, most access first.
      def roles
        ability&.roles || []
      end

      def role?(name)
        roles.include?(name.to_s.to_sym)
      end

      def can?(action, resource)
        ability ? ability.can?(action, resource) : false
      end

      def cannot?(action, resource)
        !can?(action, resource)
      end
    end
  end
end
