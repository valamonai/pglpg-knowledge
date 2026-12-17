# frozen_string_literal: true

source "https://rubygems.org"
gemspec

# Develop against the reviewed package candidate until it reaches the registry.
if ENV["STATEMENTS_PATH"]
  gem "pglpg-statements", path: ENV.fetch("STATEMENTS_PATH")
elsif ENV["RELEASED_STATEMENTS"] != "1"
  gem "pglpg-statements", git: "https://github.com/valamonai/pglpg-statements.git",
                          ref: "cced7a0829ead091afb4e3dcadfff8c1af4806a5"
end
gem "rspec", "~> 3.13"
