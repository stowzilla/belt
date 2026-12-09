# frozen_string_literal: true

module Belt
  module Authentication
    # Cognito identity for controllers. Mixed into BeltController::Base, so every
    # controller already has it:
    #
    #   class ProfilesController < ApplicationController
    #     before_action :authenticate_user!
    #
    #     def show
    #       @profile = current_user
    #     end
    #   end
    #
    # `current_user` returns a record of the app's user model (see
    # CognitoAuthenticatable), provisioned just-in-time on first sight, or, in an app
    # with no such model, the person on the token (TokenUser). Either knows its roles:
    # `current_user.roles`, `current_user.can?(:ship, :orders)`. Nothing in a
    # controller needs to decode a token, read a claim, or parse a Cognito group.
    #
    # Every ivar here is listed in ImplicitResponse::FRAMEWORK_IVARS, so an identity
    # resolved mid-action never leaks into a JSON response body.
    module Controller
      def self.included(base)
        base.extend(ClassMethods)
      end

      # Class-level declarations, Rails-style.
      module ClassMethods
        # Only callers in one of these Cognito groups reach the action:
        #
        #   class OrdersController < ApplicationController
        #     require_cognito_group :admins, :fulfillment
        #     require_cognito_group :admins, only: %i[destroy]
        #   end
        #
        # A before_action around #require_cognito_group!: 401 for nobody signed in,
        # 403 for somebody in none of the groups. Takes before_action's only:/except:.
        def require_cognito_group(*groups, only: nil, except: nil)
          names = groups.flatten.map(&:to_s)
          raise ArgumentError, 'require_cognito_group needs at least one group' if names.empty?

          guard = :"require_cognito_group_#{names.join('_or_')}_#{before_actions.size}!"
          define_method(guard) { require_cognito_group!(*names) }
          before_action guard, only: only, except: except
        end

        # Switch on an ability file (Belt::Ability) for this controller and every
        # one that inherits from it:
        #
        #   class ApplicationController < BeltController::Base
        #     authorize_with Ability
        #   end
        #
        # Every action is then checked before it runs, and one the ability doesn't
        # allow is refused: 401 for nobody signed in, 403 for somebody who may not.
        # A controller without this line, or under no such parent, is not checked.
        def authorize_with(ability_class)
          unless ability_class.is_a?(Class) && ability_class <= Belt::Ability
            raise ArgumentError, 'authorize_with needs a Belt::Ability subclass'
          end

          @ability_class = ability_class
          before_action :authorize_action!
        end

        # The ability class in force here, or nil.
        def ability_class
          return @ability_class if defined?(@ability_class) && @ability_class

          superclass.ability_class if superclass.respond_to?(:ability_class)
        end

        # Leave actions unchecked: a webhook that verifies its own signature, say.
        # Takes skip_before_action's only:/except:. Prefer `anyone do ... end` in
        # the ability file, which keeps the list of open routes in one place.
        def skip_authorization(only: nil, except: nil)
          skip_before_action :authorize_action!, only: only, except: except
        end

        # What the ability file calls this controller: :orders for OrdersController,
        # :line_items for Admin::LineItemsController. Pass a name to change it; a
        # subclass keeps the name its parent was given.
        def ability_resource(name = nil)
          @ability_resource = name.to_sym if name
          declared_ability_resource ||
            Belt::Inflector.underscore(self.name.to_s.split('::').last.to_s.delete_suffix('Controller')).to_sym
        end

        def declared_ability_resource
          return @ability_resource if defined?(@ability_resource) && @ability_resource

          superclass.declared_ability_resource if superclass.respond_to?(:declared_ability_resource)
        end
      end

      # The raw `Authorization` header, however the client cased it.
      def authorization_header
        Claims.authorization_header(event)
      end

      # The raw Bearer credential — whatever it is. An app whose API accepts its own
      # token format alongside Cognito reads it here and decides for itself.
      def bearer_token
        Claims.bearer_token(event)
      end

      # The Cognito claims on this request, or nil if there aren't any. Always
      # verified: by the API Gateway authorizer, or — for a Bearer header on a route
      # without one — by TokenVerifier against the pool's keys. Memoized including the
      # nil, so a request verifies at most once.
      def cognito_claims
        return @cognito_claims if defined?(@cognito_claims)

        config = belt_authentication_config
        @cognito_claims = Claims.from_event(event, issuer: config.issuer, client_ids: config.client_ids)
      end

      def cognito_sub
        cognito_claims && cognito_claims['sub']
      end

      def cognito_email
        cognito_claims && cognito_claims['email']
      end

      # Cognito groups on the current token. Prefer #cognito_admin? or a role on
      # #current_user over reading this directly.
      def cognito_groups
        return @cognito_groups if defined?(@cognito_groups)

        @cognito_groups = Claims.groups(cognito_claims)
      end

      # Does this token grant platform staff access? The *grant* mechanism —
      # `current_user.admin?` mirrors it, which is what the rest of the app should ask,
      # so that a user's staff status is answerable without a token in hand.
      def cognito_admin?
        cognito_groups.intersect?(belt_authentication_config.admin_groups)
      end

      # Is the caller in any of these Cognito groups? Groups are the token's, already
      # verified, so this costs nothing and needs no user model: an app whose roles
      # are just Cognito groups (admins, fulfillment) can stop here.
      def cognito_group?(*groups)
        cognito_groups.intersect?(groups.flatten.map(&:to_s))
      end

      # Guard for role-by-group. Raises NotAuthenticated (401) when nobody is signed
      # in and NotAuthorized (403) when they are but hold none of the groups. Call it
      # from a before_action of your own, or declare it with `require_cognito_group`.
      #
      # A token carries the groups it was issued with, so a change in Cognito takes
      # effect when the token is refreshed, not on the caller's next request.
      def require_cognito_group!(*groups)
        raise NotAuthenticated, 'Authentication required' if cognito_claims.nil?
        return if cognito_group?(*groups)

        raise NotAuthorized, 'Forbidden'
      end

      # The roles of the person on this request, as the ability file names them:
      # [:admin], [:admin, :fulfillment], or [] for nobody or no role. They come from
      # the token's Cognito groups, so a change in Cognito lands when the token is
      # refreshed. An app that needs it sooner overrides this.
      def current_roles
        return @current_roles if defined?(@current_roles)

        ability = self.class.ability_class
        @current_roles = ability ? ability.roles_for_groups(cognito_groups) : []
      end

      # The caller's ability (Belt::Ability), or nil without `authorize_with`.
      def current_ability
        return @current_ability if defined?(@current_ability)

        @current_ability = self.class.ability_class&.new(current_roles)
      end

      # May the caller do this? The resource defaults to this controller's, so
      # `can?(:destroy)` asks about the controller it is called in. False without
      # an ability file: there is nothing to say yes.
      def can?(action, resource = self.class.ability_resource)
        ability = self.class.ability_class
        return false unless ability
        return true if ability.public?(action, resource)

        !cognito_claims.nil? && current_ability.can?(action, resource)
      end

      # Raise unless the caller may do this: NotAuthenticated (401) for nobody
      # signed in, NotAuthorized (403) for somebody who may not. With no arguments
      # it asks about the action being run. `authorize_with` runs this before every
      # action; call it yourself for a finer check inside one.
      def authorize!(action = action_name, resource = self.class.ability_resource)
        return if can?(action, resource)
        raise NotAuthenticated, 'Authentication required' if cognito_claims.nil?

        raise NotAuthorized.new(action: action, resource: resource, roles: current_roles)
      end

      # The user behind the token on this request, or nil when the request carries no
      # Cognito identity (anonymous, or an app-specific credential such as an API key).
      #
      # With a `cognito_authenticatable` model it is that record, provisioned on first
      # sight and refreshed only on drift — see CognitoAuthenticatable.sync_from_claims!.
      # Without one it is a TokenUser: the same person, read off the token, not saved.
      # Memoized including the nil.
      #
      # It knows its roles (`current_user.roles`, `.role?`, `.can?`): the same answers
      # as `current_roles` and `current_ability`, asked on first use. See Roles.
      def current_user
        return @current_user if defined?(@current_user)

        @current_user = resolve_cognito_user
      end

      def user_signed_in?
        !current_user.nil?
      end

      # Suppress Cognito resolution for a request authenticated some other way — an
      # app's own API key, a machine token. Default false: always attempt.
      #
      # Usually unnecessary, since a credential that isn't a Cognito ID token yields no
      # claims and therefore no user. It matters when a request could carry both, and
      # the app's answer is "this caller is not a human".
      def skip_cognito_identity?
        false
      end

      # before_action guard. Raises NotAuthenticated, which Belt maps to 401.
      def authenticate_user!
        raise NotAuthenticated, 'Authentication required' unless user_signed_in?
      end

      private

      # The before_action `authorize_with` installs.
      def authorize_action!
        authorize!
      end

      def resolve_cognito_user
        return nil if skip_cognito_identity?

        claims = cognito_claims
        return nil if claims.nil?

        user = cognito_user_for(claims)
        # Hand it the way to this request's ability, for `current_user.roles`. Not
        # asked until something reads a role, so an app whose `current_roles` costs a
        # lookup doesn't pay for it here.
        user.with_ability_from { current_ability } if user.respond_to?(:with_ability_from)
        user
      end

      # The app's record when it has a `cognito_authenticatable` model, and the person
      # on the token when it doesn't.
      def cognito_user_for(claims)
        model = belt_authentication_config.user_class
        return TokenUser.from_claims(claims, admin: cognito_admin?) unless model.respond_to?(:sync_from_claims!)

        model.sync_from_claims!(
          sub: claims['sub'],
          email: claims['email'],
          name: claims['name'],
          admin: cognito_admin?,
          email_verified: claims['email_verified']
        )
      end

      def belt_authentication_config
        Belt.configuration.authentication
      end
    end
  end
end
