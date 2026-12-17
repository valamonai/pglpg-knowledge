# frozen_string_literal: true

source "https://rubygems.org"
gemspec

# Pin the public development snapshot until the first release is available.
if ENV["STATEMENTS_PATH"]
  gem "pglpg-statements", path: ENV.fetch("STATEMENTS_PATH")
else
  gem "pglpg-statements", git: "https://github.com/valamonai/pglpg-statements.git",
                          ref: "aba3250db98e584cc04b8e056ff12e3061324778"
end
gem "rspec", "~> 3.13"
