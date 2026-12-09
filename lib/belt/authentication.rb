# frozen_string_literal: true

require_relative 'errors'
require_relative 'configuration'
require_relative 'authentication/configuration'
require_relative 'authentication/token_verifier'
require_relative 'authentication/claims'
require_relative 'authentication/roles'
require_relative 'authentication/token_user'
require_relative 'authentication/cognito_authenticatable'
require_relative 'authentication/model_macro'
require_relative 'inflector'
require_relative 'ability'
require_relative 'authentication/controller'
module Belt
  # Cognito-backed identity for Belt apps.
  #
  # Cognito owns authentication (passwords, MFA, groups). Belt owns the *record* of the
  # human it authenticated, so the app can answer its own questions about them without
  # re-reading JWT claims everywhere.
  #
  # Declare it on a model, Devise-style:
  #
  #   class User < ApplicationRecord
  #     cognito_authenticatable
  #   end
  #
  # That single line supplies the identity attributes (email, name, role,
  # email_verified, last_seen_on), the EmailIndex GSI, and the class methods that
  # provision a row from a token — see Authentication::CognitoAuthenticatable.
  #
  # Controllers get `current_user`, `authenticate_user!`, `user_signed_in?` and
  # `cognito_admin?` for free (Authentication::Controller is mixed into
  # BeltController::Base), so a request never has to decode a JWT by hand. An app
  # with no user model still gets a `current_user`: the person on the token
  # (Authentication::TokenUser). Either one knows its roles (Authentication::Roles).
  #
  # Rows are provisioned just-in-time on the first authenticated request. There is no
  # signup endpoint to keep in step with Cognito's hosted UI.
  module Authentication
    # Raised when a request carries no usable Cognito identity and one is required.
    # A subclass of Belt::AuthenticationError so BeltController's existing
    # rescue_from mapping (401) applies without any app-level wiring.
    class NotAuthenticated < Belt::AuthenticationError; end

    # Raised when the caller is signed in but may not do what they asked for: see
    # Controller#authorize! and #require_cognito_group!. BeltController maps it to
    # 403, where NotAuthenticated is 401: "we know who you are, and no".
    #
    # From an ability check it carries the action, the resource and the caller's
    # roles, for an app that rescues it to say something more useful than Forbidden.
    class NotAuthorized < StandardError
      attr_reader :action, :resource, :roles

      def initialize(message = 'Forbidden', action: nil, resource: nil, roles: [])
        super(message)
        @action = action
        @resource = resource
        @roles = roles
      end
    end
  end
end
