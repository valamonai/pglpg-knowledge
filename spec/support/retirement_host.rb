# frozen_string_literal: true

# Only the synthetic host opts in. Persist the predecessor evidence in the
# same transaction as the ordinary audit row.
module RetirementHost
  attr_accessor :audit_result

  def review?(context:, **) = context.viewer.writer
  def review_after_retirement?(context:, **) = context.viewer.id != "processor"
  def resolve_after_retirement?(context:, **) = context.viewer.id != "observer"
  def retirement_scope?(**) = true
  def refresh_queue?(**) = true

  def append(context:, event:, **)
    result = super
    return result unless event.key?(:retirement)

    CitationExample::Event.create!(actor_id: context.viewer.id, action: "retirement",
                                   record_id: JSON.generate(event.fetch(:retirement).merge(id: event.fetch(:resolution_id).value)))
    audit_result.nil? ? true : audit_result
  end
end
