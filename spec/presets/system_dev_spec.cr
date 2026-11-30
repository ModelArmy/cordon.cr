require "../spec_helper"
require "file_utils"

describe Cordon::Preset::SystemDev do
  describe ".for_linux" do
    it "grants the directories that exist, read-only, and skips the rest" do
      dir = File.tempname("cordon_system_dev")
      Dir.mkdir_p(dir)
      begin
        policy = Cordon::Preset::SystemDev.for_linux([dir, "/nonexistent/include"])
        policy.read_only_paths.should eq([dir])
        policy.read_write_paths.should be_empty
        policy.allow_gpu?.should be_false
        policy.allow_network?.should be_false
        policy.env.should be_empty
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "names the alternatives links, GCC's helpers and the system headers" do
      Cordon::Preset::SystemDev::LINUX_PATHS
        .should eq(%w[/etc/alternatives /usr/libexec/gcc /usr/include])
    end

    it "grants nothing when none of the directories exist" do
      Cordon::Preset::SystemDev.for_linux(["/nonexistent/a", "/nonexistent/b"])
        .read_only_paths.should be_empty
    end
  end

  describe ".for_developer_dir" do
    it "grants the Xcode app bundle that contains the developer directory" do
      policy = Cordon::Preset::SystemDev.for_developer_dir(
        "/Applications/Xcode.app/Contents/Developer",
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
        "/nonexistent/license.plist")
      policy.read_only_paths.should eq(["/Applications/Xcode.app"])
    end

    it "grants the Command Line Tools directory itself" do
      policy = Cordon::Preset::SystemDev.for_developer_dir(
        "/Library/Developer/CommandLineTools",
        "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
        "/nonexistent/license.plist")
      policy.read_only_paths.should eq(["/Library/Developer/CommandLineTools"])
    end

    it "grants an SDK that lies outside the developer directory" do
      policy = Cordon::Preset::SystemDev.for_developer_dir(
        "/Library/Developer/CommandLineTools",
        "/opt/sdks/MacOSX.sdk",
        "/nonexistent/license.plist")
      policy.read_only_paths.should eq(["/Library/Developer/CommandLineTools", "/opt/sdks/MacOSX.sdk"])
    end

    it "grants the licence record when it exists and not otherwise" do
      file = File.tempname("cordon_license", ".plist")
      File.write(file, "")
      begin
        granted = Cordon::Preset::SystemDev.for_developer_dir("/Library/Developer/CommandLineTools", "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk", file)
        granted.read_only_paths.should contain(file)
      ensure
        File.delete?(file)
      end

      missing = Cordon::Preset::SystemDev.for_developer_dir("/Library/Developer/CommandLineTools", "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk", file)
      missing.read_only_paths.should_not contain(file)
    end

    it "grants no write access, no GPU and no environment" do
      policy = Cordon::Preset::SystemDev.for_developer_dir(
        "/Applications/Xcode.app/Contents/Developer",
        "/Applications/Xcode.app/Contents/Developer/SDK",
        "/nonexistent/license.plist")
      policy.read_write_paths.should be_empty
      policy.allow_gpu?.should be_false
      policy.allow_network?.should be_false
      policy.env.should be_empty
    end
  end

  describe ".for_current_platform" do
    {% if flag?(:linux) || flag?(:darwin) %}
      it "returns a read-only policy for this platform" do
        policy = Cordon::Preset::SystemDev.for_current_platform
        policy.read_write_paths.should be_empty
        policy.env.should be_empty
      end
    {% else %}
      it "raises UnsupportedPlatformError" do
        expect_raises(Cordon::UnsupportedPlatformError) do
          Cordon::Preset::SystemDev.for_current_platform
        end
      end
    {% end %}
  end

  it "merges into a user policy" do
    policy = Cordon::Policy.build { |p| p.read_write "/tmp/work" }
    merged = policy.merge(Cordon::Preset::SystemDev.for_developer_dir(
      "/Library/Developer/CommandLineTools",
      "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
      "/nonexistent/license.plist"))
    merged.read_write_paths.should contain("/tmp/work")
    merged.read_only_paths.should contain("/Library/Developer/CommandLineTools")
  end
end
