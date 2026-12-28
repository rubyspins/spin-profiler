# frozen_string_literal: true

# Opt-in bounded local JSONL capture writer with restrictive permissions (0600)
# and size-based rotation. Never raises to the caller.
module SpinProfiler
  class CaptureWriter
    DEFAULT_MAX_BYTES = 1_048_576
    DEFAULT_MAX_FILES = 3

    attr_reader :path, :max_bytes, :max_files, :errors, :dropped, :rotations

    def initialize(path, max_bytes = DEFAULT_MAX_BYTES, max_files = DEFAULT_MAX_FILES)
      @path = path
      @max_bytes = max_bytes > 0 ? max_bytes : DEFAULT_MAX_BYTES
      @max_files = max_files >= 1 ? max_files : 1
      @io = nil
      @written = 0
      @errors = 0
      @dropped = 0
      @rotations = 0
      @disabled = false
    end

    def disabled? = @disabled

    def write_line(line)
      return false if @disabled

      bytes = line.bytesize
      if bytes > @max_bytes
        @dropped += 1
        return false
      end
      open_file if @io.nil?
      return false if @disabled

      if @written + bytes > @max_bytes
        rotate
        return false if @disabled
      end
      @io.write(line)
      @written += bytes
      true
    rescue StandardError
      fail_writer
      false
    end

    def close
      return nil if @io.nil?

      begin
        @io.close
      rescue StandardError
      ensure
        @io = nil
      end
      nil
    end

    # Detach inherited file handle in a forked child without flushing parent buffers.
    def reset_after_fork
      close
      @written = 0
      @errors = 0
      @dropped = 0
      @rotations = 0
      @disabled = false
      nil
    end

    private

    def open_file
      dir = File.dirname(@path)
      Dir.mkdir(dir, 0o700) if dir && !dir.empty? && dir != "." && !Dir.exist?(dir)
      flags = File::CREAT | File::WRONLY | File::APPEND
      io = File.open(@path, flags, 0o600)
      io.sync = true
      File.chmod(0o600, @path)
      @written = File.exist?(@path) ? File.size(@path) : 0
      @io = io
    rescue StandardError
      fail_writer
    end

    def rotate
      close
      if @max_files <= 1
        flags = File::CREAT | File::WRONLY | File::TRUNC
        io = File.open(@path, flags, 0o600)
        io.sync = true
        File.chmod(0o600, @path)
        @io = io
        @written = 0
        @rotations += 1
        return
      end

      oldest = "#{@path}.#{@max_files - 1}"
      File.delete(oldest) if File.exist?(oldest)
      i = @max_files - 2
      while i >= 1
        src = "#{@path}.#{i}"
        dst = "#{@path}.#{i + 1}"
        File.rename(src, dst) if File.exist?(src)
        i -= 1
      end
      File.rename(@path, "#{@path}.1") if File.exist?(@path)

      flags = File::CREAT | File::WRONLY | File::TRUNC
      io = File.open(@path, flags, 0o600)
      io.sync = true
      File.chmod(0o600, @path)
      @io = io
      @written = 0
      @rotations += 1
    rescue StandardError
      fail_writer
    end

    def fail_writer
      @errors += 1
      @disabled = true
      close
    end
  end
end
