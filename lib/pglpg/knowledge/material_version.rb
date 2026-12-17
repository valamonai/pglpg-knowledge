# frozen_string_literal: true

require "digest/sha2"
require "json"
require "uri"

module Pglpg
  module Knowledge
    # The host resolves each opaque ID to the same immutable snapshot for its
    # entire lifetime. Retrieval credentials and file bytes stay in the host.
    MaterialVersion = Data.define(:id, :ref, :source, :kind, :blob_id, :sha256, :url, :retrieved_at) do
      def initialize(id:, ref:, source:, kind:, blob_id: nil, sha256: nil, url: nil, retrieved_at: nil)
        valid_refs = [ref, source].all? { |node| node.is_a?(Ref) && node.node? }
        unless valid_refs && ref.graph == source.graph && ref != source
          raise ArgumentError, "expected distinct material and source nodes in one graph"
        end
        id = text(id)
        blob_id = text(blob_id) unless blob_id.nil?
        sha256 = text(sha256).downcase.freeze unless sha256.nil?
        raise ArgumentError, "expected a SHA-256 hex digest" if sha256 && !/\A[0-9a-f]{64}\z/.match?(sha256)

        url = web_url(url) unless url.nil?
        valid = case kind
                when :file then (blob_id || sha256) && !url && retrieved_at.nil?
                when :capture then (blob_id || sha256) && url && retrieved_at.is_a?(Time)
                when :live_url then url && !blob_id && !sha256 && retrieved_at.nil?
                end
        raise ArgumentError, "invalid material version" unless valid

        super(id:, ref:, source:, kind:, blob_id:, sha256:, url:, retrieved_at: retrieved_at&.getutc&.freeze)
      end

      def pinned? = kind != :live_url

      def fingerprint
        Digest::SHA256.hexdigest(JSON.generate([1, id, ref.to_s, source.to_s, kind, blob_id, sha256,
                                                url, retrieved_at&.to_r&.to_s])).freeze
      end

      def inspect = "#<MaterialVersion #{kind}>"
      alias to_s inspect

      private

      def text(value)
        unless value.is_a?(String) && (value.ascii_only? || value.encoding == Encoding::UTF_8) &&
               value.valid_encoding? && !value.strip.empty? && !value.include?("\0")
          raise ArgumentError, "expected nonblank text"
        end

        -value
      end

      def web_url(value)
        parsed = URI.parse(text(value))
        return -value if parsed.is_a?(URI::HTTP) && parsed.host && !parsed.userinfo

        raise ArgumentError, "expected a web URL"
      rescue URI::InvalidURIError
        raise ArgumentError, "expected a web URL", cause: nil
      end
    end

    Reference = Data.define(:id, :ref, :material, :selector)
  end
end
