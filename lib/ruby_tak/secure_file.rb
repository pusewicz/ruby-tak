# frozen_string_literal: true

require "securerandom"

module RubyTAK
  # Writes files that only the owner may read. They are never readable by others,
  # not even briefly, and readers never see a partly written file.
  module SecureFile
    def write(path, data)
      temporary = "#{path}.#{SecureRandom.hex(4)}.tmp"
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(data) }
      File.rename(temporary, path)
    end
    module_function :write
  end
end
