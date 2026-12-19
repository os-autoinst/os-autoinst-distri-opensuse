# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Handles installation reboot screen, waiting until the installation is finished and ready for reboot
# Maintainer: Santiago Zarate <santiago.zarate@suse.com>

package Yam::Agama::Pom::HeadlessRebootPage;
use strict;
use warnings;

use testapi;
use utils qw(script_run_interactive);

sub new {
    my ($class, $args) = @_;
    return bless {}, $class;
}

sub expect_is_shown {
    my $self = shift;
    my $timeout = 2400;
    select_console "install-shell";
    my $interactive_prompt = [
        {
            prompt => qr/stage: Finished, active tasks: 0, progresses: 0, issues: 0, questions: 0/,
        },
        {
            prompt => qr/Installation complete/,
        },
        {
            prompt => qr/The installation finished successfully/,
        }
    ];
    script_run_interactive "agama monitor", $interactive_prompt, $timeout;
}

sub reboot {
    my ($self) = @_;
    enter_cmd "agama finish";
}

1;
