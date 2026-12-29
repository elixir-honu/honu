defmodule HonuTest.Endpoint do
  use Phoenix.Endpoint, otp_app: :honu

  socket("/live", Phoenix.LiveView.Socket)
end
