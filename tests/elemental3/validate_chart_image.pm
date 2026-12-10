# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Validate chart image
# Maintainer: unified-core@suse.com, ldevulder@suse.com

use Mojo::Base 'opensusebasetest';
use Mojo::JSON qw(decode_json);
use elemental3;
use testapi;
use serial_terminal qw(select_serial_terminal);

# Download the Helm chart from its OCI reference ('<registry>/<path>/<chart>:<tag>')
# with the registry API, as Helm is not available: the manifest gives the
# digest of the chart archive. Return the chart name.
# NOTE: only works with registries that allow anonymous pulls
sub get_oci_chart {
    my ($ref) = @_;

    $ref =~ s{^oci://}{};
    my ($name, $tag) = split_image_ref($ref);
    my ($registry, $repo) = split(m{/}, $name, 2);
    die "No repository in chart reference '${ref}'" unless ($repo);
    my ($chart) = ($repo =~ m{([^/]+)$});
    my $url = "https://${registry}/v2/${repo}";

    # A reference without tag means 'latest', as for container images
    $tag ||= 'latest';

    my $manifest = decode_json(
        script_output("curl -sf -H 'Accept: application/vnd.oci.image.manifest.v1+json' ${url}/manifests/${tag}")
    );
    my ($layer) = grep { $_->{mediaType} eq 'application/vnd.cncf.helm.chart.content.v1.tar+gzip' } @{$manifest->{layers} // []};
    die "No Helm chart found in '${ref}'" unless ($layer);
    assert_script_run("curl -sfL -o ${chart}.tgz ${url}/blobs/$layer->{digest}");

    return $chart;
}

sub run {
    # No GUI, easier and quicker to use the serial console
    select_serial_terminal();

    # TODO: remove the TOTEST_PATH fallback
    if (my $ref = get_var('CONTAINER_IMAGE_TO_TEST')) {
        my $chart = get_oci_chart($ref);

        # Basic test of the Helm chart
        assert_script_run("tar tzf ${chart}.tgz | grep -qx '${chart}/Chart.yaml'");

        # Record chart version and files list
        record_info("${chart} version", script_output("tar xzOf ${chart}.tgz ${chart}/Chart.yaml | grep -E '^(name|version|appVersion):'"));
        record_info("${chart} files", script_output("tar tzf ${chart}.tgz"));
        return;
    }

    my $tested_chart = get_required_var('TESTED_CHART');
    my $totest_path = get_required_var('TOTEST_PATH');
    my @charts;
    if ($tested_chart =~ /lcm/) {
        foreach my $chart ('lifecycle-manager-crds', 'lifecycle-manager') {
            push @charts, get_artifact_uri(
                url => $totest_path,
                dir => '/charts',
                regex => ".*${chart}-\([0-9]\\..*\)",
                prefix => "\\.tgz\$"
            );
        }
    }

    # Basic test of Helm chart images
    foreach my $uri (@charts) {
        my ($chart) = ($uri =~ m{([^/]+)\.tgz$}) or die "Cannot get chart name from '${uri}'";
        assert_script_run("curl -sf -o ${chart}.tgz $uri");
        assert_script_run("tar tzf ${chart}.tgz | grep Chart.yaml");

        # Record files list
        record_info("$chart files", script_output("tar tzf ${chart}.tgz"));
    }
}

sub test_flags {
    return {fatal => 1, milestone => 1};
}

1;
