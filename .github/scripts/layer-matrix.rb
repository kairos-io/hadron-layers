#!/usr/bin/env ruby
# frozen_string_literal: true

# Work out what the build workflow builds and publishes, for the discover job
# of .github/workflows/build.yml.
#
# Every layer is built once per architecture. A kernel-module layer, one named
# in KERNEL_LAYERS of docker-bake.hcl, is built once per architecture and per
# kernel it builds for, and each build is published as
# <version>-k<kernel>. The build for the newest of those kernels is also
# published as the plain <version>, so a reference without the suffix keeps
# working.
#
# A layer that ships no kernel module is built on every run, as it always was:
# the per-layer cache makes an unchanged one cheap. A kernel build is not,
# with up to four kernels per layer each preparing its own kernel tree, so a
# kernel build whose tag is already published from the same recipe is
# skipped. The recipe is a hash of the layer directory and of its resolved
# bake target, and the build publishes it as the label
# io.kairos.hadron.layer.recipe. So a pair (version, kernel) with no published
# image is built, a new kernel in KERNELS is built for every kernel-module
# layer, and a change to the layer (a new upstream version, a bumped
# dependency, a fixed recipe) rebuilds it for every kernel. A kernel outside a
# layer's range is reported as a warning and not built.
#
# Environment:
#   LAYERS               JSON list of layer directories (required)
#   RUNNERS              runner settings file (default .github/runners.yaml)
#   REBUILD              "true" builds every kernel build even when published
#   BAKE_PRINT_FILE      read `docker buildx bake --print` from this file
#   BAKE_VARIABLES_FILE  read `docker buildx bake --list type=variables,format=json`
#                        from this file
#   GITHUB_OUTPUT        where build_matrix and merge_matrix are written
#                        (standard output when unset)
#
# The published images are read with `docker buildx imagetools inspect`, which
# needs no login for a public package.

require "digest"
require "json"
require "open3"
require "yaml"

RECIPE_LABEL = "io.kairos.hadron.layer.recipe"
KERNEL_LABEL = "io.kairos.hadron.layer.kernel-version"
ARCHES = %w[amd64 arm64].freeze

def run(*cmd)
  out, err, status = Open3.capture3(*cmd)
  abort "#{cmd.join(" ")} failed: #{err}" unless status.success?
  out
end

def bake_print
  return File.read(ENV["BAKE_PRINT_FILE"]) if ENV["BAKE_PRINT_FILE"]

  run("docker", "buildx", "bake", "--progress=quiet", "--print")
end

def bake_variables
  json = if ENV["BAKE_VARIABLES_FILE"]
           File.read(ENV["BAKE_VARIABLES_FILE"])
         else
           run("docker", "buildx", "bake", "--progress=quiet", "--list", "type=variables,format=json")
         end
  JSON.parse(json).to_h { |v| [v["name"], v["value"]] }
end

# Convention shared with the README: the first ARG with a default value whose
# name ends in _VERSION, other than the Hadron toolchain and base versions, is
# the software version the image is tagged with.
def software_version(layer)
  line = File.foreach(File.join(layer, "Dockerfile")).find do |l|
    l.match?(/\AARG [A-Z][A-Z_0-9]*_VERSION=/) && !l.match?(/\AARG (HADRON_TOOLCHAIN_VERSION|HADRON_VERSION)=/)
  end
  abort "no software _VERSION ARG with a default value in #{layer}/Dockerfile" unless line

  line.split("=", 2).last.strip
end

def deep_sort(value)
  case value
  when Hash then value.keys.sort.to_h { |k| [k, deep_sort(value[k])] }
  when Array then value.map { |v| deep_sort(v) }
  else value
  end
end

# Hash of every file in the layer directory and of the resolved bake target
# without its tags (the tags say where the image goes, not what is in it).
def recipe(layer, target_definition)
  digest = Digest::SHA256.new
  Dir.glob("#{layer}/**/*", File::FNM_DOTMATCH).select { |f| File.file?(f) }.sort.each do |file|
    digest << file << "\0" << File.binread(file) << "\0"
  end
  digest << JSON.generate(deep_sort(target_definition.reject { |k, _| k == "tags" }))
  digest.hexdigest[0, 16]
end

# True when image:tag is published for every platform and every one carries
# the expected recipe label.
def published?(ref, platforms, expected)
  out, _err, status = Open3.capture3("docker", "buildx", "imagetools", "inspect", ref, "--format", "{{json .Image}}")
  return false unless status.success?

  images = JSON.parse(out)
  images = { platforms.first => images } if images.is_a?(Hash) && images.key?("config")
  return false unless images.is_a?(Hash)

  platforms.all? do |platform|
    images.dig(platform, "config", "Labels", RECIPE_LABEL) == expected
  end
rescue JSON::ParserError
  false
end

layers = JSON.parse(ENV.fetch("LAYERS"))
runners = YAML.safe_load_file(ENV.fetch("RUNNERS", ".github/runners.yaml"))
rebuild = ENV["REBUILD"] == "true"
bake = JSON.parse(bake_print)
variables = bake_variables
kernels = JSON.parse(variables.fetch("KERNELS"))
kernel_layers = JSON.parse(variables.fetch("KERNEL_LAYERS"))
targets = bake.fetch("target")

heavy = runners.fetch("heavy_layers")
unknown = heavy - layers
abort "runners.yaml heavy_layers names a layer that does not exist: #{unknown.join(", ")}" unless unknown.empty?

unknown = kernel_layers.keys - layers
abort "KERNEL_LAYERS in docker-bake.hcl names a layer that does not exist: #{unknown.join(", ")}" unless unknown.empty?

# A kernel build is any target labelled with a kernel version. Its layer is the
# directory it builds.
kernel_targets = targets.select { |_, t| t.dig("labels", KERNEL_LABEL) }
kernel_targets.each do |name, t|
  next if kernel_layers.key?(t["context"])

  abort "bake target #{name} is labelled #{KERNEL_LABEL} but its layer #{t["context"]} is not in KERNEL_LAYERS of docker-bake.hcl"
end

runner_for = lambda do |layer, arch|
  runners.fetch(heavy.include?(layer) ? "heavy" : "light").fetch(arch)
end

build_jobs = []
merge_jobs = []

(layers - kernel_layers.keys).each do |layer|
  version = software_version(layer)
  ARCHES.each do |arch|
    build_jobs << { "id" => layer, "layer" => layer, "target" => layer, "arch" => arch,
                    "runner" => runner_for.call(layer, arch), "version" => version,
                    "kernel" => "", "tag" => version, "alias" => false, "recipe" => "" }
  end
  merge_jobs << { "id" => layer, "layer" => layer, "version" => version, "kernel" => "",
                  "tag" => version, "alias" => false, "build" => true }
end

kernel_layers.each do |layer, range|
  version = software_version(layer)
  own = kernel_targets.select { |_, t| t["context"] == layer }
                      .sort_by { |_, t| Gem::Version.new(t.dig("labels", KERNEL_LABEL)) }
                      .reverse

  built_for = own.map { |_, t| t.dig("labels", KERNEL_LABEL) }
  kernels.each do |k|
    next if built_for.include?(k["version"])

    puts "::warning title=#{layer} skips kernel #{k["version"]}::#{layer} #{version} is not built for kernel " \
         "#{k["version"]} (Hadron #{k["hadron"]}): it is outside the kernel range \"#{range}\" that " \
         "KERNEL_LAYERS in docker-bake.hcl gives #{layer}."
  end

  own.each_with_index do |(name, t), index|
    kernel = t.dig("labels", KERNEL_LABEL)
    tag = "#{version}-k#{kernel}"
    newest = index.zero?
    image = t.fetch("tags").first.sub(/:[^:\/]*\z/, "")
    id = "#{layer}-k#{kernel}"
    hash = recipe(layer, t)
    platforms = t.fetch("platforms", ARCHES.map { |a| "linux/#{a}" })

    build = rebuild || !published?("#{image}:#{tag}", platforms, hash)
    if build
      ARCHES.each do |arch|
        build_jobs << { "id" => id, "layer" => layer, "target" => name, "arch" => arch,
                        "runner" => runner_for.call(layer, arch), "version" => version,
                        "kernel" => kernel, "tag" => tag, "alias" => newest, "recipe" => hash }
      end
    else
      puts "::notice title=#{layer} #{tag} is up to date::#{image}:#{tag} is already published from recipe #{hash}, not rebuilding it."
    end
    # The plain tag follows the newest kernel even when that build is already
    # published, so it is set again on every run.
    if build || newest
      merge_jobs << { "id" => id, "layer" => layer, "version" => version, "kernel" => kernel,
                      "tag" => tag, "alias" => newest, "build" => build }
    end
  end
end

output = ["build_matrix=#{JSON.generate(build_jobs)}", "merge_matrix=#{JSON.generate(merge_jobs)}"]
if ENV["GITHUB_OUTPUT"]
  File.open(ENV["GITHUB_OUTPUT"], "a") { |f| f.puts(output) }
end
puts output
