# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Thingie::SystemOneClassifier do
  let(:settings) do
    { 'system_one_enabled' => true, 'system_one_api_key' => 'sk-test', 'system_one_model' => 'jev-latest',
      'system_one_api_base' => 'https://example.test/api/', 'request_timeout' => 7 }
  end
  let(:classifier) { described_class.new(settings) }
  let(:questions) { { sqli: { type: :probability, instructions: 'Is there SQL injection?' } } }
  let(:three_levels) { { type: :score, instructions: 'Risk?', levels: %w[low mid high] } }

  # A judgment answering each name with a probability (Float) or a score ({ score: Float }).
  def judgment(**values)
    answers = values.transform_values do |value|
      if value.is_a?(Hash)
        instance_double(RubyLLM::Score, score: value[:score])
      else
        instance_double(RubyLLM::Probability, probability: value)
      end
    end
    instance_double(RubyLLM::Judgment).tap do |judgment|
      allow(judgment).to receive(:fetch) { |name| answers.fetch(name.to_sym) }
    end
  end

  def stub_judgment(**answers)
    allow(classifier.llm_context).to receive(:judge).and_return(judgment(**answers))
  end

  it 'returns the probability of yes and the scaled position of a score', :aggregate_failures do
    stub_judgment(sqli: 0.97, overall: { score: 1.9 })

    result = classifier.classify(state: { path: 'a.rb' }, questions: questions.merge(overall: three_levels))

    expect(result).to eq(sqli: 0.97, overall: 0.95)
  end

  it 'reads a single-level score as its position' do
    stub_judgment(overall: { score: 0 })

    result = classifier.classify(state: {}, questions: { overall: three_levels.merge(levels: %w[only]) })

    expect(result).to eq(overall: 0.0)
  end

  it 'asks the TypeSafe provider for the configured model' do
    stub_judgment(sqli: 0.1)

    classifier.classify(state: { 'path' => 'a.rb' }, questions: questions)

    expect(classifier.llm_context).to have_received(:judge)
      .with({ 'path' => 'a.rb' }, questions: questions, provider: :typesafe, model: 'jev-latest',
                                  assume_model_exists: true)
  end

  it 'configures its own context without touching the global one', :aggregate_failures do
    config = classifier.llm_context.config

    expect(config.typesafe_api_base).to eq('https://example.test/api')
    expect(config.typesafe_api_key).to eq('sk-test')
    expect(config.request_timeout).to eq(7)
    expect(RubyLLM.config.typesafe_api_key).not_to eq('sk-test')
  end

  context 'with the openai provider' do
    let(:openai_settings) { settings.merge('system_one_provider' => 'openai', 'system_one_model' => 'gpt-6-luna') }
    let(:classifier) { described_class.new(openai_settings) }

    it 'asks OpenAI Decisions for the configured model' do
      stub_judgment(sqli: 0.1)

      classifier.classify(state: { 'path' => 'a.rb' }, questions: questions)

      expect(classifier.llm_context).to have_received(:judge)
        .with({ 'path' => 'a.rb' }, questions: questions, provider: :openai, model: 'gpt-6-luna',
                                    assume_model_exists: true)
    end

    it 'gives the key to OpenAI only', :aggregate_failures do
      config = classifier.llm_context.config

      expect(config.openai_api_key).to eq('sk-test')
      expect(config.typesafe_api_key).not_to eq('sk-test')
      expect(RubyLLM.config.openai_api_key).not_to eq('sk-test')
    end

    it 'needs no API base URL' do
      expect { described_class.new(openai_settings.merge('system_one_api_base' => ' ')) }.not_to raise_error
    end

    context 'when the model declines a question' do
      let(:questions) do
        { sqli: { type: :probability, instructions: 'Is there SQL injection?' },
          xss: { type: :probability, instructions: 'Is there XSS?' }, overall: three_levels }
      end
      let(:refusal) { { 'type' => 'refusal', 'name' => 'sqli' } }
      let(:xss) { { 'type' => 'predicate', 'name' => 'xss', 'probability' => 0.3 } }
      let(:overall) do
        { 'type' => 'score', 'name' => 'overall', 'score' => 1.9, 'confidence' => 0.8,
          'probabilities' => [{ 'value' => 1, 'label' => '1', 'probability' => 0.1 },
                              { 'value' => 2, 'label' => '2', 'probability' => 0.9 }] }
      end

      # How ruby_llm reports an answer it can't parse: the response still holds every answer.
      def fail_to_parse(*answers)
        response = Faraday::Response.new(status: 200, body: { 'model' => 'gpt-6-luna', 'answers' => answers })
        allow(classifier.llm_context).to receive(:judge)
          .and_raise(RubyLLM::Error.new('OpenAI Decisions returned an invalid judgment', response: response))
      end

      it 'leaves that question empty and keeps the other answers' do
        fail_to_parse(refusal, xss, overall)

        expect(classifier.classify(state: {}, questions: questions)).to eq(sqli: nil, xss: 0.3, overall: 0.95)
      end

      it 'still fails when another question has no answer' do
        fail_to_parse(refusal, overall)

        expect { classifier.classify(state: {}, questions: questions) }
          .to raise_error(Thingie::SystemOneError, /Unexpected/)
      end

      it 'still fails when an answer is out of range' do
        fail_to_parse(refusal, xss.merge('probability' => 1.5), overall)

        expect { classifier.classify(state: {}, questions: questions) }
          .to raise_error(Thingie::SystemOneError, /Unexpected/)
      end

      it 'fails as before when the unparseable response holds no refusal' do
        fail_to_parse(xss.except('probability'), overall)

        expect { classifier.classify(state: {}, questions: questions) }
          .to raise_error(Thingie::SystemOneError, /failed.*invalid judgment/)
      end
    end
  end

  it 'rejects an unknown provider' do
    expect { described_class.new(settings.merge('system_one_provider' => 'openrouter')) }
      .to raise_error(Thingie::ConfigurationError, /system_one_provider must be 'typesafe' or 'openai'/)
  end

  it 'raises SystemOneError when the API rejects the request' do
    allow(classifier.llm_context).to receive(:judge).and_raise(RubyLLM::UnauthorizedError.new('nope'))

    expect { classifier.classify(state: {}, questions: questions) }
      .to raise_error(Thingie::SystemOneError, /failed.*nope/)
  end

  it 'raises SystemOneError when the connection fails' do
    allow(classifier.llm_context).to receive(:judge).and_raise(Faraday::ConnectionFailed.new('refused'))

    expect { classifier.classify(state: {}, questions: questions) }
      .to raise_error(Thingie::SystemOneError, /failed/)
  end

  it 'raises SystemOneError when an answer is missing' do
    stub_judgment

    expect { classifier.classify(state: {}, questions: questions) }
      .to raise_error(Thingie::SystemOneError, /Unexpected/)
  end

  [
    ['a probability above 1', 1.5, { type: :probability }],
    ['a negative probability', -0.1, { type: :probability }],
    ['a score above the last level', { score: 2.5 }, { type: :score, levels: %w[low mid high] }],
    ['an infinite score', { score: Float::INFINITY }, { type: :score, levels: %w[low mid high] }]
  ].each do |description, answer, question|
    it "raises SystemOneError for an out-of-range answer: #{description}" do
      stub_judgment(q: answer)

      expect { classifier.classify(state: {}, questions: { q: question }) }
        .to raise_error(Thingie::SystemOneError, /Unexpected/)
    end
  end

  it 'refuses to run unless enabled' do
    expect { described_class.new(settings.merge('system_one_enabled' => false)) }
      .to raise_error(Thingie::ConfigurationError, /disabled/)
  end

  {
    'system_one_api_key' => 'API_KEY',
    'system_one_model' => 'MODEL',
    'system_one_api_base' => 'API_BASE'
  }.each do |key, name|
    it "requires #{key}" do
      expect { described_class.new(settings.merge(key => ' ')) }
        .to raise_error(Thingie::ConfigurationError, /Missing SYSTEM_ONE_#{name}/)
    end
  end
end
