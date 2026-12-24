require "./spec_helper"
require "../src/cli/checker"

private def in_project(&)
  dir = File.tempname("silth-check", nil)
  Dir.mkdir_p(File.join(dir, "src"))
  File.write(File.join(dir, "src/one.cr"), "value = 1\nvalue + 1\n")
  File.write(File.join(dir, "src/two.cr"), "value = \"two\"\nvalue.upcase\n")
  Dir.cd(dir) { yield }
ensure
  FileUtils.rm_rf(dir) if dir
end

private FILES = ["src/one.cr", "src/two.cr"]

private def wait_for(io : IO::Memory, text : String, count : Int32 = 1) : Nil
  deadline = Time.instant + 60.seconds
  until io.to_s.scan(text).size >= count
    fail "no #{text.inspect} in #{io}" if Time.instant > deadline
    sleep 20.milliseconds
  end
end

describe Silth::Global::Checker do
  it "checks files as one program, each with its own local variables" do
    in_project do
      result = Silth::Global::Checker.new(files: FILES).run
      result.output.should eq("")
      result.success.should be_true
      Dir.children(Silth::Global::Checker::DIR).should eq(["files.cr"])

      File.write("src/two.cr", "1.nope\n")
      result = Silth::Global::Checker.new(files: FILES).run
      result.success.should be_false
      result.output.should contain("In src/two.cr:1:3")
      result.output.should contain("undefined method 'nope'")
    end
  end

  it "keeps a compiler waiting at the gate, which reads the files once released" do
    in_project do
      compiler = Silth::Global::Checker::Compiler.new(Silth::Global::Checker.new(files: FILES), gated: true)
      checks = 0
      compiler.wait { (checks += 1) > 3 }.should be_nil # still waiting
      File.write("src/one.cr", "1.changed_after_the_start\n")
      compiler.release
      compiler.wait.output.should contain("changed_after_the_start")
      compiler.stop
      Dir.children(Silth::Global::Checker::DIR).should eq(["files.cr"])
    end
  end

  it "notices changes of content, new and deleted files" do
    in_project do
      snapshot = Silth::Global::Checker::Snapshot.new { Dir.glob("src/*.cr") }
      snapshot.changed?.should be_false
      File.touch("src/one.cr", Time.utc + 1.hour)
      snapshot.changed?.should be_false
      File.write("src/one.cr", "2")
      File.touch("src/one.cr", Time.utc + 2.hours)
      snapshot.pending?.should be_true
      snapshot.changed?.should be_true
      snapshot.changed?.should be_false
      File.delete("src/one.cr")
      snapshot.changed?.should be_true
      File.write("src/three.cr", "3")
      snapshot.changed?.should be_true
    end
  end

  it "checks again after each change" do
    in_project do
      io = IO::Memory.new
      watcher = Silth::Global::Checker::Watcher.new(Silth::Global::Checker.new(files: FILES), io)
      spawn { watcher.run }
      wait_for(io, "type-check")
      File.write("src/two.cr", "1.nope\n")
      wait_for(io, "undefined method 'nope'")
      File.write("src/two.cr", "1.abs\n")
      wait_for(io, "type-check", 2)
      watcher.stop
    end
  end
end
