# frozen_string_literal: true

RSpec.describe "Legacy upgrade route" do
  it "redirects to the new route" do
    sign_in(Fabricate(:admin))

    get "/admin/upgrade"
    expect(response.status).to eq(301)

    uri = URI.parse(response.headers["Location"])
    expect(uri.path).to eq("/admin/update")
  end
end
