{ pkgs, ... }:
let
  latitudeEq = import ../../modules/nixos/audio/latitude-eq.nix;
  speakerPreamp = latitudeEq.preamp * 0.354813389234;
  limiterBypass = false;
  # LR4: two Butterworth sections per branch. Flat summation assumes
  # matching gains and phase; the IR and Bankstown change the final response.
  # Experimental handoff based on the IR analysis; verify by listening.
  crossoverHz = 2500.0;
  crossoverQ = 0.70710678;
  crossoverBranches = [
    {
      source = "ir_l";
      prefix = "wet_lp_l";
      label = "bq_lowpass";
      target = "ir_mix_l:In 1";
    }
    {
      source = "dry_delay_l";
      prefix = "dry_hp_l";
      label = "bq_highpass";
      target = "ir_mix_l:In 2";
    }
    {
      source = "ir_r";
      prefix = "wet_lp_r";
      label = "bq_lowpass";
      target = "ir_mix_r:In 1";
    }
    {
      source = "dry_delay_r";
      prefix = "dry_hp_r";
      label = "bq_highpass";
      target = "ir_mix_r:In 2";
    }
  ];
  crossoverNodes = pkgs.lib.concatMap (
    branch:
    map
      (stage: {
        name = "${branch.prefix}_${toString stage}";
        type = "builtin";
        label = branch.label;
        control = {
          "Freq" = crossoverHz;
          "Q" = crossoverQ;
          "Gain" = 0.0;
        };
      })
      [
        1
        2
      ]
  ) crossoverBranches;
  crossoverLinks = pkgs.lib.concatMap (branch: [
    {
      output = "${branch.source}:Out";
      input = "${branch.prefix}_1:In";
    }
    {
      output = "${branch.prefix}_1:Out";
      input = "${branch.prefix}_2:In";
    }
    {
      output = "${branch.prefix}_2:Out";
      input = branch.target;
    }
  ]) crossoverBranches;
in
{
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "effects";
      runtimeInputs = [
        pkgs.pipewire
        pkgs.wireplumber
        pkgs.jq
      ];
      text = builtins.readFile ../../modules/nixos/audio/effects-toggle.sh;
    })
  ];

  systemd.user.services.effects-routing = {
    description = "Keep application audio on the selected effects route";
    wantedBy = [ "default.target" ];
    after = [
      "pipewire.service"
      "wireplumber.service"
    ];
    requires = [ "pipewire.service" ];
    serviceConfig = {
      ExecStart = "${
        pkgs.writeShellApplication {
          name = "effects-watch";
          runtimeInputs = [
            pkgs.pipewire
            pkgs.jq
          ];
          text = builtins.readFile ../../modules/nixos/audio/effects-watch.sh;
        }
      }/bin/effects-watch";
      Restart = "always";
      RestartSec = 1;
    };
  };

  # api.alsa.soft-mixer gives PipeWire independent software volume for the
  # four speaker channels even though the ALC289 only has one shared hardware
  # amp. That also means PipeWire no longer watches the hardware mixer, and the
  # GDM -> user session transition can leave it muted/at zero. Pin it to full
  # scale once per login; software volume then works normally.
  systemd.user.services.latitude-audio-init = {
    description = "Set the ALC289 hardware mixer to full scale";
    wantedBy = [ "default.target" ];
    after = [
      "pipewire.service"
      "wireplumber.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${
        pkgs.writeShellApplication {
          name = "latitude-audio-init";
          runtimeInputs = [
            pkgs.alsa-utils
            pkgs.coreutils
          ];
          text = ''
            # Let GDM's PipeWire drop the codec before re-applying the mixer.
            sleep 6
            for _ in $(seq 1 20); do
              if amixer -c PCH sset Master 87 unmute >/dev/null 2>&1; then
                for ctl in Front Center LFE Side Headphone PCM; do
                  amixer -c PCH sset "$ctl" 87 unmute >/dev/null 2>&1 || true
                done
                exit 0
              fi
              sleep 1
            done
            exit 1
          '';
        }
      }/bin/latitude-audio-init";
    };
  };

  services.pipewire = {
    extraLv2Packages = [ pkgs.bankstown-lv2 ];
    extraConfig.pipewire = {
      "20-bankstown" = {
        # Preamp -> split -> IR/low-pass + Bankstown/delay/high-pass -> mix -> limiter.
        # Keep the existing sink ID and config filename for routing compatibility.
        "context.modules" = [
          {
            name = "libpipewire-module-filter-chain";
            # never take the whole audio server down if the plugin is missing
            flags = [ "nofail" ];
            args = {
              "node.description" = "Bankstown + IR";
              "media.name" = "Bankstown + IR";
              "filter.graph" = {
                nodes = [
                  # Reduce both channels equally before the IR and dry branches.
                  {
                    name = "eq_preamp_l";
                    type = "builtin";
                    label = "linear";
                    control = {
                      "Mult" = speakerPreamp;
                      "Add" = 0.0;
                    };
                  }
                  {
                    name = "eq_preamp_r";
                    type = "builtin";
                    label = "linear";
                    control = {
                      "Mult" = speakerPreamp;
                      "Add" = 0.0;
                    };
                  }
                  {
                    name = "bankstown";
                    # Add bass harmonics on the dry branch only.
                    type = "lv2";
                    plugin = "https://chadmed.au/bankstown";
                    control = {
                      bypass = 0;
                      # Overall strength of the bass enhancement.
                      amt = 1.5;
                      # Bass range used to generate harmonics.
                      floor = 60;
                      ceil = 260;
                      final_hp = 170;
                      # Drive for the second and third harmonics.
                      sat_second = 2.0;
                      sat_third = 1.35;
                      # Favor second harmonics for a lower, fuller bass emphasis.
                      blend = 0.25;
                    };
                  }
                  # Split the signal into IR and dry (no IR) branches.
                  {
                    name = "eq_copy_l";
                    type = "builtin";
                    label = "copy";
                  }
                  {
                    name = "eq_copy_r";
                    type = "builtin";
                    label = "copy";
                  }
                  # Match the linear-phase IR's 4096-sample delay (85.3 ms).
                  {
                    name = "dry_delay_l";
                    type = "builtin";
                    label = "delay";
                    config."max-delay" = 0.1;
                    control = {
                      "Delay (s)" = 4096.0 / 48000.0;
                      "Feedback" = 0.0;
                      "Feedforward" = 0.0;
                    };
                  }
                  {
                    name = "dry_delay_r";
                    type = "builtin";
                    label = "delay";
                    config."max-delay" = 0.1;
                    control = {
                      "Delay (s)" = 4096.0 / 48000.0;
                      "Feedback" = 0.0;
                      "Feedforward" = 0.0;
                    };
                  }
                  # Mix low-passed IR at 0.9 gain with high-passed dry at 0.7.
                  {
                    name = "ir_mix_l";
                    type = "builtin";
                    label = "mixer";
                    control = {
                      "Gain 1" = 0.9;
                      "Gain 2" = 0.7;
                    };
                  }
                  {
                    name = "ir_mix_r";
                    type = "builtin";
                    label = "mixer";
                    control = {
                      "Gain 1" = 0.9;
                      "Gain 2" = 0.7;
                    };
                  }
                  {
                    name = "ir_preamp_l";
                    type = "builtin";
                    label = "linear";
                    # Trial wet gain for the 250 Hz crossover; verify the combined response.
                    control = {
                      "Mult" = 1.0;
                      "Add" = 0.0;
                    };
                  }
                  # Apply the tonal response stored in the impulse-response WAV.
                  {
                    name = "ir_l";
                    type = "builtin";
                    label = "convolver";
                    config = {
                      filename = "${../../modules/nixos/audio/impulse.wav}";
                      channel = 0;
                      gain = 1.0;
                    };
                  }
                  {
                    name = "ir_preamp_r";
                    type = "builtin";
                    label = "linear";
                    # Trial wet gain for the 250 Hz crossover; verify the combined response.
                    control = {
                      "Mult" = 1.0;
                      "Add" = 0.0;
                    };
                  }
                  {
                    name = "ir_r";
                    # Use the WAV's right channel for the right speaker.
                    type = "builtin";
                    label = "convolver";
                    config = {
                      filename = "${../../modules/nixos/audio/impulse.wav}";
                      channel = 1;
                      gain = 1.0;
                    };
                  }
                ]
                ++ crossoverNodes
                ++ pkgs.lib.optionals (!limiterBypass) [
                  {
                    # Catch peaks above -1.5 dB with 5 ms lookahead.
                    # Limit both channels together to preserve stereo balance.
                    # Absolute path also keeps the plugin in the system closure.
                    name = "limiter";
                    type = "ladspa";
                    plugin = "${pkgs.ladspaPlugins}/lib/ladspa/fast_lookahead_limiter_1913.so";
                    label = "fastLookaheadLimiter";
                    control = {
                      "Input gain (dB)" = 0.0;
                      "Limit (dB)" = -1.5;
                      "Release time (s)" = 0.1;
                    };
                  }
                ];
                # Connections define how audio flows between the stages.
                links = [
                  {
                    output = "eq_preamp_l:Out";
                    input = "eq_copy_l:In";
                  }
                  {
                    output = "eq_preamp_r:Out";
                    input = "eq_copy_r:In";
                  }
                  {
                    output = "bankstown:out_l";
                    input = "dry_delay_l:In";
                  }
                  {
                    output = "bankstown:out_r";
                    input = "dry_delay_r:In";
                  }
                  {
                    output = "eq_copy_l:Out";
                    input = "ir_preamp_l:In";
                  }
                  {
                    output = "eq_copy_r:Out";
                    input = "ir_preamp_r:In";
                  }
                  {
                    output = "eq_copy_l:Out";
                    input = "bankstown:in_l";
                  }
                  {
                    output = "eq_copy_r:Out";
                    input = "bankstown:in_r";
                  }
                  {
                    output = "ir_preamp_l:Out";
                    input = "ir_l:In";
                  }
                  {
                    output = "ir_preamp_r:Out";
                    input = "ir_r:In";
                  }
                ]
                ++ crossoverLinks
                ++ pkgs.lib.optionals (!limiterBypass) [
                  {
                    output = "ir_mix_l:Out";
                    input = "limiter:Input 1";
                  }
                  {
                    output = "ir_mix_r:Out";
                    input = "limiter:Input 2";
                  }
                ];
                inputs = [
                  "eq_preamp_l:In"
                  "eq_preamp_r:In"
                ];
                outputs =
                  if limiterBypass then
                    [
                      "ir_mix_l:Out"
                      "ir_mix_r:Out"
                    ]
                  else
                    [
                      "limiter:Output 1"
                      "limiter:Output 2"
                    ];
              };
              "capture.props" = {
                "node.name" = "bankstown_sink";
                "media.class" = "Audio/Sink";
                "audio.position" = [
                  "FL"
                  "FR"
                ];
              };
              "playback.props" = {
                "node.passive" = true;
                "node.target" = "alsa_output.pci-0000_00_1f.3.analog-stereo";
                "target.object" = "alsa_output.pci-0000_00_1f.3.analog-stereo";
                "stream.dont-remix" = true;
                "audio.position" = [
                  "FL"
                  "FR"
                ];
              };
            };
          }
        ];
      };
      "21-effects-off" = {
        "context.modules" = [
          {
            name = "libpipewire-module-filter-chain";
            flags = [ "nofail" ];
            args = {
              "node.description" = "Effects Off (-8 dB)";
              "media.name" = "Effects Off (-8 dB)";
              "filter.graph" = {
                nodes = [
                  {
                    name = "off_gain_l";
                    type = "builtin";
                    label = "linear";
                    control = {
                      "Mult" = 0.4;
                      "Add" = 0.0;
                    };
                  }
                  {
                    name = "off_gain_r";
                    type = "builtin";
                    label = "linear";
                    control = {
                      "Mult" = 0.4;
                      "Add" = 0.0;
                    };
                  }
                ];
                inputs = [
                  "off_gain_l:In"
                  "off_gain_r:In"
                ];
                outputs = [
                  "off_gain_l:Out"
                  "off_gain_r:Out"
                ];
              };
              "capture.props" = {
                "node.name" = "effects_off_sink";
                "media.class" = "Audio/Sink";
                "audio.position" = [
                  "FL"
                  "FR"
                ];
              };
              "playback.props" = {
                "node.passive" = true;
                "node.target" = "alsa_output.pci-0000_00_1f.3.analog-stereo";
                "target.object" = "alsa_output.pci-0000_00_1f.3.analog-stereo";
                "stream.dont-remix" = true;
                "audio.position" = [
                  "FL"
                  "FR"
                ];
              };
            };
          }
        ];
      };
    };

    wireplumber.extraConfig = {
      "60-effects-routing" = {
        "wireplumber.settings"."node.stream.restore-target" = false;
      };
      # The ALC289 has one shared hardware amp for all four speaker channels.
      # Soft mixing lets PipeWire keep independent software volume per channel
      # instead of trying to drive four hardware faders that don't exist.
      "99-latitude-soft-mixer" = {
        "monitor.alsa.rules" = [
          {
            matches = [
              { "device.name" = "alsa_card.pci-0000_00_1f.3"; }
            ];
            actions = {
              "update-props" = {
                "api.alsa.soft-mixer" = true;
              };
            };
          }
        ];
      };
    };
  };
}
