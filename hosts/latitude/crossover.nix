{ ... }:
let
  # ---------------------------------------------------------------------------
  # Tunables
  # ---------------------------------------------------------------------------
  #
  # 250 Hz Linkwitz-Riley 4th order (LR4). An LR4 is two cascaded 2nd-order
  # Butterworth sections. Each section therefore uses Q = 1/sqrt(2), NOT the
  # Q values of a 4th-order Butterworth filter.
  crossoverHz = 250.0;
  crossoverQ = 0.70710678;

  # Linear branch gains. 1.0 = unity (0 dB), 0.5 = -6 dB, 2.0 = +6 dB.
  # Keep these at unity while initially verifying the crossover. Adjust a
  # whole pair with the top/bottom values, or trim one side with the per-side
  # values below.
  topGainDefault = 1.0;
  bottomGainDefault = 1.0;
  topLeftGain = topGainDefault;
  topRightGain = topGainDefault;
  bottomLeftGain = bottomGainDefault;
  bottomRightGain = bottomGainDefault;

  # ---------------------------------------------------------------------------
  # Physical output channel map
  # ---------------------------------------------------------------------------
  #
  # The ALC289's 4-channel PCM has a fixed ALSA channel map of:
  #     FL FR LFE LFE
  # which was verified at runtime with:
  #     amixer -c1 contents
  #     # numid=68,iface=PCM,name='Playback Channel Map':
  #     #   values=3,4,8,8   (ALSA 3=FL, 4=FR, 8=LFE)
  #
  # Slots 3 and 4 drive the bottom speaker pair (HDA pin 0x17 / DAC 0x06).
  #
  # PipeWire's live "Analog Surround 4.0" hardware node, however, exposes its
  # ports as [ FL, FR, RL, RR ] because it uses the surround-40 profile:
  #     pw-dump | jq '.[] | select(.id==101) | .info.props["audio.position"]'
  #     # [ FL, FR, RL, RR ]
  #
  # The filter-chain playback stream must use the labels exposed by that live
  # hardware node, otherwise stream.dont-remix prevents the LFE-labelled ports
  # from linking to RL/RR. Therefore channels 3 and 4 are labelled RL/RR here;
  # they still land in ALSA PCM slots 3 and 4, which the codec maps to LFE/LFE
  # and therefore to the bottom speakers. This is a label difference only,
  # not a different physical route.
  #
  # If a future kernel/PipeWire version exposes the same card as
  # [ FL, FR, LFE, LFE ], change this to:
  #     [ "FL" "FR" "LFE" "LFE" ]
  playbackPositions = [
    "FL"
    "FR"
    "RL"
    "RR"
  ];

  # Stable PipeWire node name for the physical ALC289 analog output. Using the
  # node name avoids hard-coding an unstable ALSA card index.
  hardwareTarget = "alsa_output.pci-0000_00_1f.3.analog-surround-40";

  # Volume model:
  #   - The ALC289 is forced onto software volume by the WirePlumber rule
  #     below. GNOME volume keys then attenuate all four channels, including
  #     the bottom pair, which has no usable hardware volume.
  #   - Keep the physical sink at a safe level (50% is a reasonable cap) and
  #     use the virtual sink's volume as the crossover master. Do not run the
  #     physical sink at 100%: switching to it directly would be very loud.
  #   - The physical sink volume and the virtual sink volume multiply. Setting
  #     the physical sink to 50% and the virtual sink to 100% gives the same
  #     maximum as the direct analog path at 50%.

  # ---------------------------------------------------------------------------
  # Graph helpers
  # ---------------------------------------------------------------------------
  mkBiquad = name: label: {
    type = "builtin";
    inherit name label;
    control = {
      "Freq" = crossoverHz;
      "Q" = crossoverQ;
      "Gain" = 0.0;
    };
  };

  mkGain = name: mult: {
    type = "builtin";
    inherit name;
    label = "linear";
    control = {
      "Mult" = mult;
      "Add" = 0.0;
    };
  };

  nodes = [
    # Split each stereo input into a top (high-pass) and bottom (low-pass)
    # branch. A copy node is required because a graph output may only be
    # linked to one filter input.
    {
      name = "copy_in_l";
      type = "builtin";
      label = "copy";
    }
    {
      name = "copy_in_r";
      type = "builtin";
      label = "copy";
    }

    # Top-left: two cascaded 2nd-order Butterworth high-pass sections = LR4 HP.
    (mkBiquad "hp_top_l_1" "bq_highpass")
    (mkBiquad "hp_top_l_2" "bq_highpass")
    (mkGain "top_l_gain" topLeftGain)

    # Top-right: two cascaded 2nd-order Butterworth high-pass sections = LR4 HP.
    (mkBiquad "hp_top_r_1" "bq_highpass")
    (mkBiquad "hp_top_r_2" "bq_highpass")
    (mkGain "top_r_gain" topRightGain)

    # Bottom-left: two cascaded 2nd-order Butterworth low-pass sections = LR4 LP.
    # Left and right stay separate; the bottom pair is deliberately not mixed.
    (mkBiquad "lp_bottom_l_1" "bq_lowpass")
    (mkBiquad "lp_bottom_l_2" "bq_lowpass")
    (mkGain "bottom_l_gain" bottomLeftGain)

    # Bottom-right: two cascaded 2nd-order Butterworth low-pass sections = LR4 LP.
    (mkBiquad "lp_bottom_r_1" "bq_lowpass")
    (mkBiquad "lp_bottom_r_2" "bq_lowpass")
    (mkGain "bottom_r_gain" bottomRightGain)
  ];

  links = [
    # Stereo inputs -> per-channel branch copies.
    {
      output = "copy_in_l:Out";
      input = "hp_top_l_1:In";
    }
    {
      output = "copy_in_l:Out";
      input = "lp_bottom_l_1:In";
    }
    {
      output = "copy_in_r:Out";
      input = "hp_top_r_1:In";
    }
    {
      output = "copy_in_r:Out";
      input = "lp_bottom_r_1:In";
    }

    # Cascaded biquads and branch gain: top-left.
    {
      output = "hp_top_l_1:Out";
      input = "hp_top_l_2:In";
    }
    {
      output = "hp_top_l_2:Out";
      input = "top_l_gain:In";
    }

    # Cascaded biquads and branch gain: top-right.
    {
      output = "hp_top_r_1:Out";
      input = "hp_top_r_2:In";
    }
    {
      output = "hp_top_r_2:Out";
      input = "top_r_gain:In";
    }

    # Cascaded biquads and branch gain: bottom-left.
    {
      output = "lp_bottom_l_1:Out";
      input = "lp_bottom_l_2:In";
    }
    {
      output = "lp_bottom_l_2:Out";
      input = "bottom_l_gain:In";
    }

    # Cascaded biquads and branch gain: bottom-right.
    {
      output = "lp_bottom_r_1:Out";
      input = "lp_bottom_r_2:In";
    }
    {
      output = "lp_bottom_r_2:Out";
      input = "bottom_r_gain:In";
    }
  ];
in
{
  # Force PipeWire to use software volume for the ALC289 instead of the ALSA
  # mixer. This is important for the rear/bottom speakers: pin 0x17 has no
  # usable hardware volume steps, and the PCM control goes from muted to very
  # loud with a tiny movement. Software volume scales all four PCM channels
  # together, so the bottom pair is attenuated safely and the same master
  # volume applies to both the crossover and the direct analog path.
  services.pipewire.wireplumber.extraConfig."60-latitude-soft-mixer" = {
    "monitor.alsa.rules" = [
      {
        matches = [
          {
            "device.name" = "alsa_card.pci-0000_00_1f.3";
          }
        ];
        actions.update-props."api.alsa.soft-mixer" = true;
      }
    ];
  };

  services.pipewire.extraConfig.pipewire."22-latitude-crossover" = {
    "context.modules" = [
      {
        name = "libpipewire-module-filter-chain";
        # Keep the audio server alive if the filter-chain module cannot load.
        flags = [ "nofail" ];
        args = {
          "node.description" = "Latitude 7440 Crossover";
          "media.name" = "Latitude 7440 Crossover";

          "filter.graph" = {
            inherit nodes links;

            # Stereo capture side: the virtual sink accepts normal FL/FR audio.
            inputs = [
              "copy_in_l:In"
              "copy_in_r:In"
            ];

            # Four output channels: top L, top R, bottom L, bottom R.
            # Do not reorder these outputs; they correspond one-to-one with
            # playbackPositions below.
            outputs = [
              "top_l_gain:Out"
              "top_r_gain:Out"
              "bottom_l_gain:Out"
              "bottom_r_gain:Out"
            ];
          };

          "capture.props" = {
            "node.name" = "latitude_7440_crossover";
            "node.description" = "Latitude 7440 Crossover";
            "media.class" = "Audio/Sink";
            "audio.position" = [
              "FL"
              "FR"
            ];
            # Do not let WirePlumber hide the virtual sink or remix its input.
            "audio.channels" = 2;
          };

          "playback.props" = {
            # Prefix with "output." so the existing effects watcher ignores
            # this filter-chain playback stream.
            "node.name" = "output.latitude_7440_crossover";
            # Passive: this stream must not become the default sink. The
            # virtual sink above is what the user selects in GNOME.
            "node.passive" = true;
            "node.target" = hardwareTarget;
            "target.object" = hardwareTarget;
            # Keep the four graph outputs in the exact slots we specified.
            "stream.dont-remix" = true;
            "audio.position" = playbackPositions;
            "audio.channels" = 4;
          };
        };
      }
    ];
  };
}
