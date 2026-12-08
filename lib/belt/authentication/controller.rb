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
    # CognitoAuthenticatable), provisioned just-in-time on first sight. Nothing in a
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

      # The user record behind the token on this request, or nil when the request
      # carries no Cognito identity (anonymous, or an app-specific credential such as
      # an API key).
      #
      # Provisioned on first sight and refreshed only on drift — see
      # CognitoAuthenticatable.sync_from_claims!. Memoized including the nil.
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

      def resolve_cognito_user
        return nil if skip_cognito_identity?

        claims = cognito_claims
        return nil if claims.nil?

        model = belt_authentication_config.user_class
        return nil unless model.respond_to?(:sync_from_claims!)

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
