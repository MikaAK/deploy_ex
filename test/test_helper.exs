Code.require_file("support/shared_certificate/fake_ssm.exs", __DIR__)
Code.require_file("support/shared_certificate/cert_factory.exs", __DIR__)
Code.require_file("support/shared_certificate/container.exs", __DIR__)

ExUnit.start(exclude: [:real_systemd])
