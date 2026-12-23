# frozen_string_literal: true

require "digest"
require "rubygems/package"
require_relative "../lib/pglpg/knowledge/version"

archive = ARGV.fetch(0)
package = Gem::Package.new(archive)
package.verify
spec = package.spec
abort "wrong package" unless spec.name == "pglpg-knowledge" && spec.version.to_s == Pglpg::Knowledge::VERSION
abort "wrong minimum Ruby" unless spec.required_ruby_version == Gem::Requirement.new(">= 4.0")
abort "missing MFA requirement" unless spec.metadata["rubygems_mfa_required"] == "true"
deps = spec.runtime_dependencies.to_h { |d| [d.name, d.requirement.to_s] }
abort "unexpected dependencies" unless deps == { "pglpg" => "~> 0.6.0", "pglpg-statements" => "= 0.2.1.pre.1" }

tracked = IO.popen(%w[git ls-files -z], &:read).split("\0")
abort "cannot read package manifest" unless $?.success? && !tracked.empty?
expected = tracked.grep(%r{\A(?:lib/.+\.rb|examples/[^/]+\.rb|docs/[^/]+\.md|README\.md|CHANGELOG\.md|LICENSE)\z})
files = package.contents.sort
unless files == expected.sort
  abort "missing #{expected - files}, unexpected #{files - expected}"
end
digest = Digest::SHA256.file(archive).hexdigest
File.write("#{archive}.sha256", "#{digest}  #{File.basename(archive)}\n")
puts "Verified #{files.size} files in #{spec.full_name}, SHA-256 #{digest}"
