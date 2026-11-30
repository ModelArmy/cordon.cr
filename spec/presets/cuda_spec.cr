require "../spec_helper"
require "file_utils"

describe Cordon::Preset::Cuda do
  describe ".for_root" do
    it "grants a toolkit directory read-only" do
      dir = File.tempname("cordon_cuda")
      Dir.mkdir_p(dir)
      begin
        policy = Cordon::Preset::Cuda.for_root(dir)
        policy.read_only_paths.should eq([dir, File.realpath(dir)].uniq!)
        policy.read_write_paths.should be_empty
        policy.allow_gpu?.should be_false
        policy.allow_network?.should be_false
        policy.env.should be_empty
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "grants the directory a symlinked root resolves to" do
      target = File.tempname("cordon_cuda_13")
      link = File.tempname("cordon_cuda_link")
      Dir.mkdir_p(target)
      begin
        File.symlink(target, link)
        policy = Cordon::Preset::Cuda.for_root(link)
        policy.read_only_paths.should eq([link, File.realpath(target)])
      ensure
        FileUtils.rm_rf(target)
        File.delete?(link)
      end
    end

    it "raises PolicyError when the toolkit is not installed" do
      expect_raises(Cordon::PolicyError, /no CUDA toolkit/) do
        Cordon::Preset::Cuda.for_root("/nonexistent/cuda")
      end
    end
  end
end
