package Koha::Plugin::Com::OpenFifth::Oracle::UploadController;

use Modern::Perl;

use Mojo::Base 'Mojolicious::Controller';
use Koha::DateUtils qw( dt_from_string );
use Koha::File::Transports;
use File::Spec;
use JSON qw( decode_json );
use C4::Context;

# C4::Context has no ->user method; the logged-in user lives in userenv.
sub _submitting_user {
    my $userenv = C4::Context->userenv;
    return ( ref $userenv eq 'HASH' && $userenv->{id} ) ? $userenv->{id} : 'api';
}

=head1 API

=head2 Class Methods

=head3 upload

Handle upload/save operations for Oracle reports

=cut

sub upload {
    my $c = shift->openapi->valid_input or return;

    # Get the plugin instance
    my $plugin_class = "Koha::Plugin::Com::OpenFifth::Oracle";
    my $plugin = $plugin_class->new();

    # Get parameters
    my $from = $c->validation->param('from');
    my $to = $c->validation->param('to');
    my $type = $c->validation->param('type');
    my $exclude = $c->validation->param('exclude') // 1;

    # Parse dates
    my $startdate = eval { dt_from_string($from) };
    my $enddate = eval { dt_from_string($to) };

    unless ($startdate && $enddate) {
        return $c->render(
            status => 400,
            openapi => {
                success => Mojo::JSON->false,
                message => "Invalid date parameters"
            }
        );
    }

    # TO is exclusive: the actual scanned window ends the day before the
    # user-selected TO date, mirroring the report UI labels ("Closed on
    # or after" / "Closed before") and the cron's day-granular window.
    my $effective_enddate = $enddate->clone->subtract( days => 1 );

    # Validate type
    unless ($type && ($type eq 'income' || $type eq 'invoices')) {
        return $c->render(
            status => 400,
            openapi => {
                success => Mojo::JSON->false,
                message => "Invalid report type. Must be 'income' or 'invoices'"
            }
        );
    }

    # Check output configuration
    my $output = $plugin->retrieve_data('output');

    if ($output eq 'upload') {
        # Get transport configuration
        my $transport = Koha::File::Transports->find( $plugin->retrieve_data('transport_server') );
        unless ($transport) {
            return $c->render(
                status => 503,
                openapi => {
                    success => Mojo::JSON->false,
                    message => "No SFTP transport configured"
                }
            );
        }

        # Generate report
        my $filename = $plugin->_generate_filename($type);
        my $report = $plugin->_generate_report( $startdate, $effective_enddate, $type, $filename, $exclude );

        unless ($report) {
            return $c->render(
                status => 500,
                openapi => {
                    success => Mojo::JSON->false,
                    message => "Failed to generate report"
                }
            );
        }

        # Get configured upload directory for this report type
        my $upload_dir = $type eq 'income'
            ? $plugin->retrieve_data('upload_dir_income')
            : $plugin->retrieve_data('upload_dir_invoices');
        $upload_dir //= '';
        $upload_dir =~ s{/+$}{};    # trim trailing slashes (cosmetic);
                                    # leading slash is preserved so the
                                    # operator decides absolute vs relative

        # Upload to SFTP
        eval {
            my $connect_result = $transport->connect;
            unless ($connect_result) {
                my $error_detail = $c->_extract_transport_error($transport, 'connection');
                return $c->render(
                    status => 424,
                    openapi => {
                        success => Mojo::JSON->false,
                        message => "SFTP connection failed: " . $error_detail->{message},
                        error_detail => $error_detail
                    }
                );
            }

            # Set the remote working directory explicitly via the public
            # change_directory() API. This is portable across the 24.11
            # transport API (no options-hash on upload_file) and newer.
            if ( $upload_dir ne ''
                && !$transport->change_directory($upload_dir) )
            {
                my $error_detail =
                  $c->_extract_transport_error($transport, 'change_directory');
                return $c->render(
                    status => 424,
                    openapi => {
                        success => Mojo::JSON->false,
                        message => "Failed to change to upload directory '$upload_dir': "
                                 . $error_detail->{message},
                        error_detail => $error_detail
                    }
                );
            }

            open my $fh, '<', \$report;
            my $upload_result = $transport->upload_file( $fh, $filename );
            close $fh;

            if ($upload_result) {
                # Record submission
                my $user = _submitting_user();
                if ($type eq 'invoices') {
                    $plugin->_mark_invoices_submitted($plugin->{_processed_invoices}, $filename, $user);
                } else {
                    $plugin->_mark_cashups_submitted($plugin->{_processed_cashups}, $filename, $user);
                }

                return $c->render(
                    status => 200,
                    openapi => {
                        success => Mojo::JSON->true,
                        message => "File uploaded successfully to SFTP server",
                        filename => $filename
                    }
                );
            } else {
                my $error_detail = $c->_extract_transport_error($transport, 'upload');
                return $c->render(
                    status => 424,
                    openapi => {
                        success => Mojo::JSON->false,
                        message => "SFTP upload failed: " . $error_detail->{message},
                        error_detail => $error_detail
                    }
                );
            }
        };

        if ($@) {
            return $c->render(
                status => 424,
                openapi => {
                    success => Mojo::JSON->false,
                    message => "SFTP upload exception: $@"
                }
            );
        }
    } else {
        # Save to local file
        my $filename = $plugin->_generate_filename($type);
        my $report = $plugin->_generate_report( $startdate, $effective_enddate, $type, $filename, $exclude );

        unless ($report) {
            return $c->render(
                status => 500,
                openapi => {
                    success => Mojo::JSON->false,
                    message => "Failed to generate report"
                }
            );
        }

        my $file_path = File::Spec->catfile( $plugin->bundle_path, 'output', $filename );

        eval {
            open( my $fh, '>', $file_path ) or die "Unable to open $file_path: $!";
            print $fh $report;
            close($fh);

            # Record submission
            my $user = _submitting_user();
            if ($type eq 'invoices') {
                $plugin->_mark_invoices_submitted($plugin->{_processed_invoices}, $filename, $user);
            } else {
                $plugin->_mark_cashups_submitted($plugin->{_processed_cashups}, $filename, $user);
            }

            return $c->render(
                status => 200,
                openapi => {
                    success => Mojo::JSON->true,
                    message => "File saved successfully to server",
                    filename => $filename
                }
            );
        };

        if ($@) {
            return $c->render(
                status => 500,
                openapi => {
                    success => Mojo::JSON->false,
                    message => "Error saving file: $@"
                }
            );
        }
    }
}

=head3 _extract_transport_error

Helper method to extract detailed error information from a transport object

=cut

sub _extract_transport_error {
    my ( $self, $transport, $operation ) = @_;

    my $error_detail = {
        operation => $operation,
        message   => 'Unknown error'
    };

    # Extract error from transport status field
    if ( my $status_json = $transport->status ) {
        eval {
            my $status = decode_json($status_json);
            if ( $status->{operations} && ref $status->{operations} eq 'ARRAY' ) {
                # Find the most recent error operation
                for my $op ( reverse @{ $status->{operations} } ) {
                    if ( $op->{status} eq 'error' && $op->{detail} ) {
                        $error_detail->{message} = $op->{detail}->{error} || 'Unknown error';

                        # Only include status_code if it's defined and numeric
                        if ( defined $op->{detail}->{status} && $op->{detail}->{status} =~ /^\d+$/ ) {
                            $error_detail->{status_code} = int( $op->{detail}->{status} );
                        }

                        # Only include path if it's defined and non-empty
                        if ( defined $op->{detail}->{path} && $op->{detail}->{path} ne '' ) {
                            $error_detail->{path} = $op->{detail}->{path};
                        }

                        # Only include error_raw if defined and non-empty
                        if ( defined $op->{detail}->{error_raw} && $op->{detail}->{error_raw} ne '' ) {
                            $error_detail->{error_raw} = $op->{detail}->{error_raw};
                        }

                        $error_detail->{operation} = $op->{code} if $op->{code};
                        last;
                    }
                }
            }
        };
    }

    # Extract error from object messages (in-memory, more immediate)
    if ( my $messages = $transport->object_messages ) {
        for my $msg ( reverse @{$messages} ) {
            if ( $msg->type eq 'error' ) {
                my $payload = $msg->payload;
                if ($payload) {
                    $error_detail->{message} = $payload->{error} || $error_detail->{message};

                    # Only include status_code if it's defined and numeric
                    if ( defined $payload->{status} && $payload->{status} =~ /^\d+$/ ) {
                        $error_detail->{status_code} = int( $payload->{status} );
                    }

                    # Only include path if it's defined and non-empty
                    if ( defined $payload->{path} && $payload->{path} ne '' ) {
                        $error_detail->{path} = $payload->{path};
                    }

                    # Only include error_raw if defined and non-empty
                    if ( defined $payload->{error_raw} && $payload->{error_raw} ne '' ) {
                        $error_detail->{error_raw} = $payload->{error_raw};
                    }
                }
                $error_detail->{operation} = $msg->message if $msg->message;
                last;
            }
        }
    }

    return $error_detail;
}

1;
