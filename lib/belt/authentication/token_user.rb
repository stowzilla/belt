# frozen_string_literal: true

module Belt
  module Authentication
    # `current_user` for an app with no user model: the person on the token, and
    # nothing saved anywhere.
    #
    #   current_user.email            # "sam@example.com"
    #   current_user.roles            # [:fulfillment]
    #   current_user.can?(:ship, :orders)
    #
    # It answers what a `cognito_authenticatable` record answers about identity (id,
    # email, name, admin?, email_verified?), so a controller reads the same either
    # way. An app that wants a row per person declares the model and gets that instead.
    #
    # It keeps the handful of claims below and not the token's whole payload, so
    # rendering one (`@profile = current_user`) can't hand a client anything else.
    class TokenUser
      include Roles

      USERNAME_CLAIM = 'cognito:username'

      # The Cognito sub. `id` because that is what a user record calls it.
      attr_reader :id, :email, :name, :username

      # The user for a set of verified claims, or nil when they carry no sub.
      def self.from_claims(claims, admin: false)
        return nil if claims.nil? || claims['sub'].to_s.empty?

        new(claims, admin: admin)
      end

      # Build one with .from_claims, which is what says "nobody" for a token with no sub.
      def initialize(claims, admin: false)
        @id = claims['sub'].to_s
        email = claims['email'].to_s.strip.downcase
        @email = email.empty? ? nil : email
        @name = display_name(claims['name'])
        username = claims[USERNAME_CLAIM].to_s
        @username = username.empty? ? nil : username
        @email_verified = Claims.truthy?(claims['email_verified'])
        @admin = admin ? true : false
      end

      alias sub id

      # Platform staff: the token carries one of `admin_groups`. The same question
      # `cognito_admin?` answers, and separate from the ability file's roles.
      def admin?
        @admin
      end

      def email_verified?
        @email_verified
      end

      # What a rendered user is. Roles are left out, as they are on a record: ask
      # `current_ability.as_json` for those.
      def to_h
        { id: id, email: email, name: name, username: username, email_verified: email_verified?,
          admin: admin? }.compact
      end

      def as_json(*)
        to_h.transform_keys(&:to_s)
      end

      def ==(other)
        other.is_a?(TokenUser) && other.id == id
      end
      alias eql? ==

      def hash
        [self.class, id].hash
      end

      def inspect
        "#<#{self.class.name} id=#{id.inspect} email=#{email.inspect}>"
      end

      private

      # The `name` claim is optional. Same fallback as a record: the email's local part.
      def display_name(name)
        given = name.to_s.strip
        return given unless given.empty?

        @email&.split('@')&.first
      end
    end
  end
end
