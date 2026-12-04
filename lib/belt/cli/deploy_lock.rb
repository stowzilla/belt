# frozen_string_literal: true

require 'digest'
require 'tmpdir'

module Belt
  module CLI
    # Machine-wide advisory lock (flock on a file in Dir.tmpdir) that makes a
    # second deploy wait for the first instead of racing it. The OS drops the
    # lock when the process exits, so a killed deploy never leaves it stuck.
    module DeployLock
      def self.hold(key, waiting_message)
        path = File.join(Dir.tmpdir, "belt-deploy-#{Digest::SHA256.hexdigest(key)[0, 16]}.lock")
        File.open(path, File::RDWR | File::CREAT, 0o644) do |file|
          unless file.flock(File::LOCK_EX | File::LOCK_NB)
            puts waiting_message
            file.flock(File::LOCK_EX)
          end
          yield
        end
      end
    end
  end
end
