# frozen_string_literal: true

# Completes a two-party submission with fixed values and saves the PDFs that
# DocuSeal generates for it (the signed document of each party and the audit
# trail) to VISUALCI_DIR, so VisualCI can compare them between commits.
RSpec.describe 'Generated PDFs', if: ENV['VISUALCI_DIR'].present? do
  let(:account) { create(:account, name: 'Acme Property Management') }
  let(:user) do
    create(:user, account:, first_name: 'Sarah', last_name: 'Miller', email: 'sarah.miller@example.com')
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
    # Prints the signer name and the document ID next to each signature.
    AccountConfig.create!(account:, key: AccountConfig::WITH_SIGNATURE_ID, value: true)
  end

  # The ID printed next to each signature is the attachment's UUID: give each one a fixed UUID so the
  # signed documents are the same on every run.
  def image_attachment(submitter)
    @attachment_count = (@attachment_count || 0) + 1
    ActiveStorage::Attachment.create!(
      uuid: format('00000000-0000-4000-8000-%012d', @attachment_count),
      blob: ActiveStorage::Blob.create_and_upload!(io: Rails.root.join('spec/fixtures/sample-image.png').open,
                                                   filename: 'sample-image.png', content_type: 'image/png'),
      name: :attachments,
      record: submitter
    )
  end

  def value_for(field, submitter, index)
    case field['type']
    when 'text' then index.zero? ? 'דוד כהן' : 'Emma Wilson'
    when 'date' then index.zero? ? '1990-04-12' : '1987-11-03'
    when 'checkbox' then true
    when 'radio', 'select' then field['options'].first['value']
    when 'multiple' then field['options'].first(2).pluck('value')
    when 'number' then index.zero? ? 42 : 7
    when 'cells' then 'AB1234'
    when 'phone' then '+15555550123'
    when 'signature', 'initials', 'image' then image_attachment(submitter).uuid
    end
  end

  it 'saves the signed documents and the audit trail' do
    travel_to Time.utc(2026, 1, 15, 10, 30) do
      template = create(:template, account:, author: user, name: 'Lease Agreement', submitter_count: 2,
                                   except_field_types: %w[payment file stamp])

      template.submitters.first['name'] = 'השוכר'
      template.submitters.last['name'] = 'Landlord'

      # The factory puts both parties' fields in the same places: move the second party's down the page.
      second_party_uuid = template.submitters.last['uuid']
      template.fields.each do |field|
        next unless field['submitter_uuid'] == second_party_uuid

        field['areas'].each { |area| area['y'] += 0.45 }
      end
      template.save!

      submission = create(:submission, template:, created_by_user: user, slug: 'visualci-demo-submission')

      names = ['דוד כהן', 'Emma Wilson']
      emails = ['david@example.com', 'emma@example.com']

      submitters =
        template.submitters.each_with_index.map do |template_submitter, index|
          create(:submitter, submission:, uuid: template_submitter['uuid'], name: names[index],
                             email: emails[index], slug: "visualci-demo-submitter-#{index}")
        end

      submitters.each_with_index do |submitter, index|
        values =
          submission.template_fields.select { |f| f['submitter_uuid'] == submitter.uuid }.to_h do |field|
            [field['uuid'], value_for(field, submitter, index)]
          end

        submitter.update!(values: values.compact, completed_at: Time.current + index.minutes,
                          ip: '203.0.113.10', ua: 'Mozilla/5.0 (VisualCI demo)')

        %w[view_form complete_form].each_with_index do |event_type, i|
          create(:submission_event, submission:, submitter:, event_type:,
                                    event_timestamp: Time.current + index.minutes - (1 - i).minutes,
                                    data: { ip: '203.0.113.10', ua: 'Mozilla/5.0 (VisualCI demo)',
                                            sid: "visualci#{index}", uid: 1000 + index })
        end
      end

      Submissions.maybe_update_completed_at(submission)

      submitters.each { |submitter| ProcessSubmitterCompletionJob.new.perform('submitter_id' => submitter.id) }

      dir = ENV.fetch('VISUALCI_DIR')
      FileUtils.mkdir_p(dir)

      submitters.each_with_index do |submitter, index|
        submitter.reload.documents.each do |document|
          File.binwrite(File.join(dir, "signed-document-party-#{index + 1}.pdf"), document.download)
        end
      end

      File.binwrite(File.join(dir, 'audit-trail.pdf'), submission.reload.audit_trail.download)

      expect(Dir[File.join(dir, '*.pdf')].size).to eq(3)
    end
  end
end
