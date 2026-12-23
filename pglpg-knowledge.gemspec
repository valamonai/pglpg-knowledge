# frozen_string_literal: true

require_relative "lib/pglpg/knowledge/version"

Gem::Specification.new do |spec|
  spec.name = "pglpg-knowledge"
  spec.version = Pglpg::Knowledge::VERSION
  spec.authors = ["valamon.ai"]
  spec.summary = "Review policies and host interfaces for typed statements"
  spec.description = "Configure review choices, bind viewer-scoped services and query questions through a host adapter."
  spec.homepage = "https://github.com/valamonai/pglpg-knowledge"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 4.0"
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/master/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"
  spec.files = Dir["lib/**/*.rb", "examples/**/*.rb", "README.md", "CHANGELOG.md", "LICENSE", "docs/*.md"]
  spec.require_paths = ["lib"]
  spec.add_dependency "pglpg", "~> 0.6.0"
  spec.add_dependency "pglpg-statements", "= 0.2.1.pre.2"
end
