# frozen_string_literal: true

require "pglpg/statements"
require_relative "knowledge/version"

module Pglpg
  module Knowledge
    class ConfigurationError < ArgumentError; end
    class AccessDenied < StandardError; end
    class AdapterError < StandardError; end

    def self.define(vocabulary:, &block)
      Registry.new(vocabulary:, &block)
    end
  end
end

require_relative "knowledge/identifiers"
require_relative "knowledge/host"
require_relative "knowledge/constraints"
require_relative "knowledge/validator"
require_relative "knowledge/registry"
require_relative "knowledge/source_provenance"
require_relative "knowledge/source_traversal"
require_relative "knowledge/source_queries"
require_relative "knowledge/scoped_reads"
require_relative "knowledge/private_paths"
require_relative "knowledge/session"
require_relative "knowledge/questions"
require_relative "knowledge/immutable_table"
require_relative "knowledge/postgres_insert"
require_relative "knowledge/postgres_assertions"
require_relative "knowledge/assertions"
require_relative "knowledge/postgres_assessments"
require_relative "knowledge/assessments"
require_relative "knowledge/question_review"
require_relative "knowledge/question_selection"
require_relative "knowledge/postgres_queue"
require_relative "knowledge/postgres_questions"
require_relative "knowledge/material_version"
require_relative "knowledge/version_availability"
require_relative "knowledge/selector"
require_relative "knowledge/graph_paths"
require_relative "knowledge/postgres_references"
require_relative "knowledge/references"
require_relative "knowledge/postgres_citations"
require_relative "knowledge/citations"
require_relative "knowledge/resolution_graph"
require_relative "knowledge/postgres_resolutions"
require_relative "knowledge/resolution_reader"
require_relative "knowledge/resolutions"
require_relative "knowledge/views"
require_relative "knowledge/view_reader"
require_relative "knowledge/accepted_facts"
require_relative "knowledge/retirement_review"
require_relative "knowledge/packed_uuids"
require_relative "knowledge/queue_snapshot"
require_relative "knowledge/queue_classifications"
require_relative "knowledge/postgres_change_journal"
require_relative "knowledge/postgres_graph_directory"
require_relative "knowledge/postgres_fact_candidates"
require_relative "knowledge/exact_day_index"
require_relative "knowledge/postgres_queue_projection"
require_relative "knowledge/postgres_single_acceptance"
require_relative "knowledge/postgres_path_index"
require_relative "knowledge/postgres_scalar_support"
