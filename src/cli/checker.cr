require "colorize"
require "digest/sha256"

module Silth::Global
  # Type-checks an application without generating code, once (`silth check`) or
  # after every change (`silth check --watch`).
  #
  # The files are required by one generated program, so each keeps its own local
  # variables, exactly as in a build:
  #
  # ```
  # require "../../lib/silth/src/silth" # the framework first
  # require "./files"                   # then the application, listed there
  # ```
  #
  # In watch mode that program has a *gate* between the two lines: a macro that
  # reads a named pipe. A compiler started ahead of time loads Crystal's prelude
  # and the framework, then waits at the gate. A change opens the gate, and only
  # the application is left to read and type.
  class Checker
    DIR = "tmp/silth-check"
    # The compiler's garbage collector spends up to a quarter of a check growing
    # its heap: start with a large one (memory is only used once touched).
    GC_HEAP = "1000000000"

    record Result, success : Bool, output : String, elapsed : Time::Span

    getter dir : String
    getter? specs : Bool

    def initialize(@specs : Bool = false, @files : Array(String) = [] of String, @dir : String = DIR)
    end

    # The files to check: the given ones, or every target of `shard.yml` and,
    # with `--spec`, the specs.
    def files : Array(String)
      return @files unless @files.empty?
      files = Checker.targets
      files.concat(Dir.glob("spec/**/*_spec.cr").sort) if @specs
      files
    end

    # Checks once.
    def run : Result
      compiler = Compiler.new(self, gated: false)
      compiler.wait
    ensure
      compiler.try &.stop
    end

    # Writes the list of files the program requires.
    def write_files : Nil
      Dir.mkdir_p(@dir)
      File.write(File.join(@dir, "files.cr"), requires(files))
    end

    # The program given to the compiler; it waits on *gate* before the application.
    def program(gate : String?) : String
      String.build do |io|
        io << requires(["lib/silth/src/silth.cr"]) if File.exists?("lib/silth/src/silth.cr")
        io << %(require "spec"\n) if @specs
        io << %({% raise "silth check stopped" unless system("read _ < #{Process.quote(gate)} && echo go") == "go\\n" %}\n) if gate
        io << %(require "./files"\n)
      end
    end

    # `require` lines relative to `dir` (Crystal has no absolute requires).
    private def requires(files : Array(String)) : String
      base = Path[@dir].expand
      files.join { |file| "require #{relative(Path[file].expand, base).inspect}\n" }
    end

    private def relative(file : Path, base : Path) : String
      path = file.relative_to(base).to_posix.to_s
      path.starts_with?("../") ? path : "./#{path}"
    end

    # One run of the Crystal compiler.
    class Compiler
      @@sequence = 0

      @process : Process
      @gate : File?
      @gate_path : String?
      @program_path : String
      @output = IO::Memory.new
      @started = Time.instant
      @finished = ::Channel(Process::Status).new(1)

      def initialize(checker : Checker, gated : Bool)
        checker.write_files
        id = "#{Process.pid}-#{@@sequence += 1}"
        @program_path = File.join(checker.dir, "check-#{id}.cr")
        open_gate_pipe(File.join(checker.dir, "gate-#{id}")) if gated
        File.write(@program_path, checker.program(@gate_path))
        env = {"GC_INITIAL_HEAP_SIZE" => ENV["GC_INITIAL_HEAP_SIZE"]? || GC_HEAP}
        @process = Process.new("crystal", ["build", "--no-codegen", "--no-color", @program_path], env: env, output: :pipe, error: :pipe)
        collect
      end

      # Lets a waiting compiler read the application (it may still be loading the
      # framework: the pipe keeps the message). The check is timed from here.
      def release : Nil
        @started = Time.instant
        @gate.try do |gate|
          gate.puts "go"
          gate.flush
        end
      end

      # Waits for the end of the check; the block, called several times a second,
      # returns true to give up (nil is returned then).
      def wait(& : -> Bool) : Result?
        loop do
          select
          when status = @finished.receive
            return Result.new(status.success?, @output.to_s, Time.instant - @started)
          when timeout(Watcher::INTERVAL)
            return nil if yield
          end
        end
      end

      def wait : Result
        wait { false }.not_nil!
      end

      # Ends the compiler and removes its files. Closing the pipe also ends the
      # shell waiting at the gate.
      def stop : Nil
        @process.terminate unless @process.terminated?
      rescue RuntimeError # it just ended
      ensure
        @gate.try &.close
        {@program_path, @gate_path}.each { |path| File.delete?(path) if path }
      end

      # Opened for reading and writing, a named pipe blocks neither side's
      # `open`, and the reader gets an end of file if this process dies.
      private def open_gate_pipe(path : String) : Nil
        raise Silth::Error.new("mkfifo #{path} failed") unless Process.run("mkfifo", [path]).success?
        @gate_path = path
        @gate = File.open(path, "r+")
      end

      private def collect : Nil
        spawn(name: "silth-check") do
          errors = @process.error
          done = ::Channel(Nil).new
          text = IO::Memory.new
          spawn { IO.copy(errors, text) rescue nil; done.send(nil) }
          IO.copy(@process.output, @output) rescue nil
          done.receive
          @output << text.to_s
          @finished.send(@process.wait)
        end
      end
    end

    # `silth check --watch`: checks after each change, with the next compiler
    # already warm.
    class Watcher
      INTERVAL = 150.milliseconds
      # Editors and code generators write several files in a row: wait for a pause.
      SETTLE = 50.milliseconds

      def initialize(@checker : Checker, @io : IO = STDERR)
        @sources = Snapshot.new { app_files }
        @libraries = Snapshot.new { Dir.glob("shard.lock", "lib/*/src/**/*.{cr,ecr}", follow_symlinks: true) }
      end

      @compiler : Compiler?
      @stopped = false

      # Checks now, then after each change until `stop`.
      def run : Nil
        compiler = warm_up
        @io.puts "Checking… (the first check of a project also compiles its template macros)".colorize(:dark_gray)
        until @stopped
          @checker.write_files
          compiler.release
          result = compiler.wait { @stopped || changed? }
          break if @stopped
          compiler = warm_up # for the next change, while the developer reads
          next unless result # changed during the check: start over
          Checker.report(result, @checker.files.size, @io)
          @io.puts "Waiting for changes…".colorize(:dark_gray)
          until @stopped || changed?
            sleep INTERVAL
          end
          # The warm compiler already read the framework: replace it if that changed.
          compiler = warm_up if @libraries.changed? && !@stopped
        end
      end

      def stop : Nil
        @stopped = true
        @compiler.try &.stop
      end

      # Replaces the current compiler by a new one, loading the framework.
      private def warm_up : Compiler
        @compiler.try &.stop
        @compiler = Compiler.new(@checker, gated: true)
      end

      # True when the content of a source changed (saving an identical file does
      # not count), once the files are quiet.
      private def changed? : Bool
        return @libraries.pending? unless @sources.changed?
        loop do
          sleep SETTLE
          break unless @sources.changed?
        end
        true
      end

      private def app_files : Array(String)
        patterns = ["src/**/*.{cr,ecr}", "config/**/*.cr", "db/**/*.cr", "shard.yml"]
        patterns << "spec/**/*.cr" if @checker.specs?
        (Dir.glob(patterns) + @checker.files).uniq
      end
    end

    # The state of a set of files, to notice changes of content.
    class Snapshot
      alias Entry = {Time, String}

      def initialize(&@files : -> Array(String))
        @entries = {} of String => Entry
        @entries = read
      end

      # True when a file appeared, disappeared or has another content since the
      # last call.
      def changed? : Bool
        current = read
        changed = current.size != @entries.size || current.any? { |path, entry| @entries[path]?.try(&.[1]) != entry[1] }
        @entries = current
        changed
      end

      # Like `changed?`, but the change is still reported by the next call.
      def pending? : Bool
        previous = @entries
        changed?.tap { @entries = previous }
      end

      # A file is read again only when its modification time changed.
      private def read : Hash(String, Entry)
        @files.call.each_with_object({} of String => Entry) do |path, entries|
          time = File.info(path).modification_time
          known = @entries[path]?
          entries[path] = known && known[0] == time ? known : {time, Digest::SHA256.hexdigest(File.read(path))}
        rescue File::Error # deleted meanwhile
        end
      end
    end

    # The `main` files of the targets in `shard.yml`.
    def self.targets : Array(String)
      return [] of String unless File.exists?("shard.yml")
      targets = YAML.parse(File.read("shard.yml"))["targets"]?.try(&.as_h?) || return [] of String
      targets.values.compact_map { |t| t["main"]?.try(&.as_s?) }.select { |f| File.exists?(f) }.uniq
    end

    # Prints a result the way `silth check` does.
    def self.report(result : Result, count : Int32, io : IO = STDERR) : Nil
      seconds = result.elapsed.total_seconds.round(1)
      if result.success
        io.puts "#{"✔".colorize(:green)} #{count} file(s) type-check (#{seconds}s)"
      else
        io.puts result.output.lines.reject(&.includes?("Warning")).join('\n')
        io.puts "#{"✖".colorize(:red)} type errors (#{seconds}s)"
      end
    end
  end
end
