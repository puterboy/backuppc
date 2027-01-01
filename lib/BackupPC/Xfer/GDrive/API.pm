#============================================================= -*-perl-*-
#
# BackupPC::Xfer::GDrive::API package
#
# DESCRIPTION
#
#   All contact with Google: signing in, sending requests, deciding what to do
#   about errors, and turning errors into messages that say how to fix them.
#
#   This module knows nothing about BackupPC.  The object that sends the
#   requests can be replaced, so tests can simulate Google.
#
# ERRORS
#
#   Methods return undef if they fail.  $api->error then returns a hash:
#
#     action   "item": only this item is affected, and the run can go on
#              "stop": nothing else will work either
#     reason   a short code, from Google if it sent one ("notFound")
#     status   the HTTP status, or 599 if there was no answer
#     message  what failed, why, and what to do about it
#
#   No message contains a password, a token or an authorization header.
#
# AUTHOR
#   Jeff Kosowsky
#
# COPYRIGHT
#   Copyright (C) 2026  Jeff Kosowsky
#
#   This program is free software: you can redistribute it and/or modify
#   it under the terms of the GNU General Public License as published by
#   the Free Software Foundation, either version 3 of the License, or
#   (at your option) any later version.
#
#   This program is distributed in the hope that it will be useful,
#   but WITHOUT ANY WARRANTY; without even the implied warranty of
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#   GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
#========================================================================

package BackupPC::Xfer::GDrive::API;

use strict;
use warnings;

use Compress::Zlib ();
use Digest::SHA qw(sha256);
use HTTP::Tiny;
use MIME::Base64 qw(encode_base64url);

#
# Listings are large, and JSON::XS is much faster.  JSON::PP comes with Perl.
#
my $JSON_CLASS = eval { require JSON::XS; 1 } ? "JSON::XS" : do { require JSON::PP; "JSON::PP" };

use constant AUTH_URL  => "https://accounts.google.com/o/oauth2/v2/auth";
use constant TOKEN_URL => "https://oauth2.googleapis.com/token";
use constant API_URL   => "https://www.googleapis.com/drive/v3/";

#
# What a login may do.  Google applies it to the whole account.
#
use constant SCOPE_READ  => "https://www.googleapis.com/auth/drive.readonly";
use constant SCOPE_WRITE => "https://www.googleapis.com/auth/drive";

use constant FOLDER_TYPE => "application/vnd.google-apps.folder";

#
# The longest wait between two tries, in seconds
#
use constant MAX_WAIT => 64;

#
# Get a new access token this many seconds before the old one expires
#
use constant TOKEN_MARGIN => 120;

#
# The status that HTTP::Tiny reports if there was no usable answer
#
use constant NO_ANSWER => 599;

#
# How often a listing starts again if Google rejects its page token
#
use constant MAX_LIST_RESTARTS => 2;

#
# Files with the certificates of the public authorities, on common systems
#
my @CA_FILES = qw(
  /etc/ssl/certs/ca-certificates.crt
  /etc/pki/tls/certs/ca-bundle.crt
  /etc/ssl/ca-bundle.pem
  /etc/ssl/cert.pem
  /usr/local/share/certs/ca-root-nss.crt
);

#
# What to do about each reason that Google gives.  Reasons that are not
# listed are judged by the HTTP status.
#
my %ACTION = (
    rateLimitExceeded               => "retry",
    userRateLimitExceeded           => "retry",
    sharingRateLimitExceeded        => "retry",
    backendError                    => "retry",
    internalError                   => "retry",
    accessNotConfigured             => "stop",
    SERVICE_DISABLED                => "stop",
    insufficientPermissions         => "stop",
    ACCESS_TOKEN_SCOPE_INSUFFICIENT => "stop",
    dailyLimitExceeded              => "stop",
    quotaExceeded                   => "stop",
    storageQuotaExceeded            => "stop",
    invalid_client                  => "stop",
    invalid_grant                   => "stop",
    unauthorized_client             => "stop",
);

#
# Why a request failed and how to fix it, by reason.  %h becomes the host, and
# %p the program that signs in.
#
my %HELP = (
    invalid_client => "the client ID or client secret is wrong.\n"
      . "To fix: check \$Conf{GDriveClientId} and \$Conf{GDriveClientSecret} for host '%h' against the Google Cloud"
      . " console.",
    invalid_grant => "the saved login for host '%h' has expired or was revoked.\n"
      . "To fix: run  %p setup --write %h  and sign in again.\n"
      . "If this happens every 7 days, your Google app is in \"Testing\" status.  See GDRIVE-SETUP.md, step 5.",
    accessNotConfigured => "the Google Drive API is not enabled for your Google Cloud project.\n"
      . "To fix: enable it as in GDRIVE-SETUP.md, step 2, and wait a few minutes.",
    insufficientPermissions => "the saved login for host '%h' does not have the access level this needs.\n"
      . "To fix: run  %p setup --write %h  and allow everything Google asks about.",
    quotaExceeded => "a Google usage limit was reached.\nTo fix: try again tomorrow, when Google resets its limits.",
    storageQuotaExceeded => "the Google account has no storage space left.\nTo fix: free some space, then try again.",
    lookup      => "this server could not look up Google's address.\nTo fix: check its network connection and DNS.",
    certificate => "the connection was not secure, because the certificate could not be verified.  Nothing was sent.\n"
      . "To fix: check this server's clock, update its CA certificates, and check for a proxy that intercepts HTTPS.",
    noAnswer => "Google could not be reached, or did not answer in time.\nTo fix: check the network, then try again.",
);
$HELP{SERVICE_DISABLED}                = $HELP{accessNotConfigured};
$HELP{ACCESS_TOKEN_SCOPE_INSUFFICIENT} = $HELP{insufficientPermissions};
$HELP{dailyLimitExceeded}              = $HELP{quotaExceeded};
$HELP{unauthorized_client}             = $HELP{invalid_client};

###########################################################################
# Setup
###########################################################################

#
# Create the object.  Arguments:
#
#   clientId, clientSecret  the Google OAuth client
#   refreshToken            the saved login; not needed for exchangeCode()
#   host                    BackupPC host name, used in messages
#   authProgram             how to start BackupPC_gdriveAuth, used in messages
#   timeout                 seconds without data before a try fails (300)
#   maxRetries              retries after a temporary error (8)
#   log                     function that gets a message about each retry
#   http, sleep             replacements for HTTP::Tiny and sleep, for tests
#
# Dies with a message if a secure connection is not possible here.
#
sub new
{
    my($class, %args) = @_;
    my $api = bless {
        host        => "<host>",
        authProgram => "BackupPC_gdriveAuth",
        timeout    => 300,
        maxRetries => 8,
        log        => sub { },
        sleep      => sub { select(undef, undef, undef, $_[0]) },
        %args,
    }, $class;
    $api->{json} = $JSON_CLASS->new->utf8;
    $api->{http} ||= _newHttp($api->{timeout});
    return $api;
}

#
# Create the HTTP client.  HTTP::Tiny does not check who it is talking to
# unless told to, and then needs to know which authorities to trust.
#
sub _newHttp
{
    my($timeout) = @_;
    my($ok, $why) = HTTP::Tiny->can_ssl;
    die("Secure connections are not possible: $why\n") if ( !$ok );

    my($caFile) = grep { defined && -r } $ENV{SSL_CERT_FILE}, @CA_FILES;
    die(    "Can't find this server's CA certificates, which are needed to verify Google's identity.\n"
          . "To fix: install the ca-certificates package, or set SSL_CERT_FILE.\n")
      if ( !defined($caFile) );

    #
    # Redirects are not followed, because the authorization header would go
    # along to the new address
    #
    return HTTP::Tiny->new(
        agent        => "BackupPC-gdrive (gzip)",
        timeout      => $timeout,
        max_redirect => 0,
        verify_SSL   => 1,
        SSL_options  => {SSL_ca_file => $caFile},
    );
}

#
# Return details of the last failure, as described at the top
#
sub error
{
    my($api) = @_;

    return $api->{error};
}

###########################################################################
# Signing in
###########################################################################

#
# Return a new random secret for one sign-in, 43 characters long.
#
# It is used twice: as "state", to recognize our own sign-in when the browser
# comes back, and as the PKCE verifier, so that a stolen code is useless.
#
sub randomSecret
{
    open(my $fh, "<:raw", "/dev/urandom") || die("Can't open /dev/urandom: $!\n");
    my $got = read($fh, my $bytes, 32);
    close($fh);
    die("Can't read /dev/urandom\n") if ( !$got || $got != 32 );
    return encode_base64url($bytes);
}

#
# Return the address of Google's sign-in page.
#
# "offline" and "consent" are what make Google return a refresh token, also
# to a user who has signed in before.
#
sub signInUrl
{
    my($api, %args) = @_;

    return
      AUTH_URL . "?"
      . $api->{http}->www_form_urlencode(
        [
            client_id             => $api->{clientId},
            redirect_uri          => $args{redirectUri},
            response_type         => "code",
            scope                 => $args{scope},
            state                 => $args{state},
            code_challenge        => encode_base64url(sha256($args{verifier})),
            code_challenge_method => "S256",
            access_type           => "offline",
            prompt                => "consent",
        ]
      );
}

#
# Exchange the code from the browser for a login, and start using it.
#
# Returns the refresh token, which is the login to save.
#
sub exchangeCode
{
    my($api, %args) = @_;

    my $reply = $api->_requestToken(
        code          => $args{code},
        code_verifier => $args{verifier},
        redirect_uri  => $args{redirectUri},
        grant_type    => "authorization_code",
    ) || return;
    if ( !$reply->{refresh_token} ) {
        return $api->_fail("stop", "noRefreshToken", 200,
            "Google sign-in failed: Google did not return a login to save.");
    }
    return $api->{refreshToken} = $reply->{refresh_token};
}

#
# Return true if the current login has this scope.  Signs in if needed.
#
# SCOPE_WRITE includes everything that SCOPE_READ allows.
#
sub hasScope
{
    my($api, $scope) = @_;

    $api->_accessToken() || return;
    my %granted = map { $_ => 1 } split(" ", $api->{scope} // "");
    return $granted{$scope} || $scope eq SCOPE_READ && $granted{+SCOPE_WRITE} ? 1 : 0;
}

#
# Return an access token, which is valid for about an hour.  It is kept in
# memory only.
#
sub _accessToken
{
    my($api) = @_;

    return $api->{accessToken} if ( $api->{accessToken} && time() < $api->{expires} );
    my %needed = (
        clientId     => "\$Conf{GDriveClientId}",
        clientSecret => "\$Conf{GDriveClientSecret}",
        refreshToken => "the saved login",
    );
    foreach my $field ( sort(keys(%needed)) ) {
        next if ( defined($api->{$field}) && $api->{$field} ne "" );
        return $api->_fail("stop", "missingSetting", 0,
                "Google Drive login failed: $needed{$field} is not set for host '$api->{host}'.\n"
              . "To fix: run  $api->{authProgram} setup --write $api->{host}");
    }
    $api->_requestToken(refresh_token => $api->{refreshToken}, grant_type => "refresh_token") || return;
    return $api->{accessToken};
}

#
# Ask Google's sign-in server for an access token, and remember it
#
sub _requestToken
{
    my($api, %form) = @_;

    my $body = $api->{http}->www_form_urlencode(
        {
            client_id     => $api->{clientId},
            client_secret => $api->{clientSecret},
            %form
        }
    );
    my $reply = $api->_request(
        "Google Drive login",
        "POST",
        TOKEN_URL,
        {
            headers => {"Content-Type" => "application/x-www-form-urlencoded"},
            content => $body,
        }
    ) || return;
    if ( !$reply->{access_token} ) {
        return $api->_fail("stop", "noAccessToken", 200, "Google Drive login failed: Google's answer has no token.");
    }
    $api->{accessToken} = $reply->{access_token};
    $api->{expires}     = time() + ($reply->{expires_in} || 3600) - TOKEN_MARGIN;
    $api->{scope}       = $reply->{scope};
    return $reply;
}

###########################################################################
# Reading Drive
###########################################################################

#
# Return the name and address of the account that is signed in:
# {displayName => ..., emailAddress => ...}
#
sub account
{
    my($api) = @_;
    my $reply = $api->_get("Reading the account name", "about", fields => "user(displayName,emailAddress)") || return;

    return $reply->{user};
}

#
# Return the metadata of one item.  The ID "root" is My Drive.
#
sub item
{
    my($api, $id, $fields) = @_;

    return $api->_get(
        "Reading Drive item '$id'", "files/" . _escape($id),
        fields => $fields || "id,name,mimeType,trashed",
        supportsAllDrives => "true",
    );
}

#
# Return up to $limit items of a folder, by name
#
sub firstItems
{
    my($api, $folderId, $limit) = @_;
    my $reply = $api->_get(
        "Listing Drive folder '$folderId'", "files",
        q                         => quote($folderId) . " in parents and trashed = false",
        orderBy                   => "folder,name",
        pageSize                  => $limit,
        fields                    => "files(id,name,mimeType)",
        supportsAllDrives         => "true",
        includeItemsFromAllDrives => "true",
    ) || return;

    return $reply->{files};
}

#
# Find a folder by its path in My Drive, such as "/Work/2024".
#
# If several folders have the same name, the oldest is used, which is also
# the one that keeps its name in a backup.  Returns its metadata.
#
sub folderByPath
{
    my($api, $path) = @_;
    my $folder = $api->item("root") || return;
    my $done = "";

    foreach my $name ( grep { $_ ne "" } split(m{/}, $path) ) {
        my $reply = $api->_get(
            "Looking for Drive folder '$done/$name'", "files",
            q => quote($folder->{id})
              . " in parents and name = "
              . quote($name)
              . " and mimeType = "
              . quote(FOLDER_TYPE)
              . " and trashed = false",
            orderBy  => "createdTime",
            pageSize => 1000,
            fields   => "files(id,name,mimeType)",
        ) || return;

        #
        # Drive's search ignores upper and lower case; paths do not
        #
        ($folder) = grep { _bytes($_->{name}) eq _bytes($name) } @{$reply->{files}};
        if ( !$folder ) {
            return $api->_fail("item", "notFound", 404,
                    "Drive has no folder '$done/$name'.\n"
                  . "To fix: check the spelling, including upper and lower case, in \$Conf{GDriveShareName}.");
        }
        $done .= "/$name";
    }
    return $folder;
}

#
# Return all items that match a Drive search, as a list of metadata.
#
# $what describes the listing in messages, and $fields names the metadata to
# get for each item.  Options:
#
#   orderBy       sort order
#   resourceKeys  {ID => key} of the folders in the search that need one
#   keep          function that returns true for the items to return; without
#                 it, all are returned.  It saves memory in a long listing.
#
# A listing is complete or it fails, because a missing item would look like
# a deleted one.
#
sub list
{
    my($api, $what, $search, $fields, %options) = @_;

    return $api->_pages(
        $what, "files", "files",
        [
            q                         => $search,
            pageSize                  => 1000,
            fields                    => "nextPageToken,incompleteSearch,files($fields)",
            supportsAllDrives         => "true",
            includeItemsFromAllDrives => "true",
            $options{orderBy} ? (orderBy => $options{orderBy}) : (),
        ],
        resourceKeys => $options{resourceKeys},
        keep         => $options{keep}
    );
}

#
# Return the position in Drive's list of changes at this moment, for
# changesSince()
#
sub changePosition
{
    my($api) = @_;
    my $reply = $api->_get("Reading the change position", "changes/startPageToken", supportsAllDrives => "true")
      || return;

    return $reply->{startPageToken} if ( defined($reply->{startPageToken}) );
    return $api->_fail("stop", "noChangePosition", 200, "Reading the change position failed: Google sent none.");
}

#
# Return the changes since a position, as a list of
# {fileId => ..., removed => ..., file => {$fields}}.
# A deleted item has no {file}.
#
sub changesSince
{
    my($api, $position, $fields) = @_;

    return $api->_pages(
        "Reading the changes during this backup",
        "changes", "changes",
        [
            pageSize                  => 1000,
            fields                    => "nextPageToken,changes(fileId,removed,file($fields))",
            includeRemoved            => "true",
            supportsAllDrives         => "true",
            includeItemsFromAllDrives => "true",
        ],
        firstToken => $position
    );
}

#
# Read all pages of a listing and return the items in $field together.
# Options are "resourceKeys" and "keep", as in list(), and "firstToken".
#
sub _pages
{
    my($api, $what, $path, $field, $params, %options) = @_;
    my $keep       = $options{keep} || sub { 1 };
    my $firstToken = $options{firstToken};
    my @keys       = %{$options{resourceKeys} || {}} ? (resourceKeys => $options{resourceKeys}) : ();

    for ( my $restart = 0 ; ; $restart++ ) {
        my($token, @items) = ($firstToken);
        my $reply;
        do {
            $reply = $api->_get(
                $what, $path,
                @$params, @keys, defined($token) ? (pageToken => $token) : ()
            );
            if ( $reply && $reply->{incompleteSearch} ) {
                return $api->_fail("stop", "incompleteSearch", 200,
                    "$what failed: Google could not search everything.\nTo fix: try again later.");
            }
            if ( $reply ) {
                push(@items, grep { $keep->($_) } @{$reply->{$field} || []});
                $token = $reply->{nextPageToken};
            }
        } while ( $reply && defined($token) );
        return \@items if ( $reply );

        #
        # A page token can go stale in the middle.  The pages read so far
        # might not fit a new one, so start from the first page.
        #
        my $isStale = $api->{error}{status} == 400 && defined($token) && $token ne ($firstToken // "");
        return if ( !$isStale || $restart >= MAX_LIST_RESTARTS );
        $api->{log}->("$what: Google rejected the position in the listing; starting it again");
    }
}

###########################################################################
# Sending requests
###########################################################################

#
# Send a request to the Drive API and return the decoded answer.
#
# $what describes it in messages.  The access token goes only to API_URL.
# The parameter "resourceKeys" is a hash, {ID => key}, and is sent as a header.
#
sub _get
{
    my($api, $what, $path, %params) = @_;
    my %headers = ("Accept-Encoding" => "gzip");
    if ( my $keys = delete($params{resourceKeys}) ) {
        $headers{"X-Goog-Drive-Resource-Keys"} = join(",", map { "$_/$keys->{$_}" } sort(keys(%$keys)));
    }
    my $query = $api->{http}->www_form_urlencode({map { _bytes($_) } %params});
    my $url = API_URL . $path . ($query eq "" ? "" : "?$query");

    #
    # Google can end a login early.  If so, get a new access token, once.
    #
    foreach my $try ( 1, 2 ) {
        my $token = $api->_accessToken() || return;
        my $reply = $api->_request($what, "GET", $url, {headers => {%headers, Authorization => "Bearer $token"}});
        return $reply if ( $reply || $api->{error}{status} != 401 );
        delete($api->{accessToken});
    }
    return;
}

#
# Send a request, repeating it after temporary errors.
#
# Returns the decoded JSON answer, or undef after recording the error.
#
sub _request
{
    my($api, $what, $method, $url, $options) = @_;

    for ( my $try = 0 ; ; $try++ ) {
        my $response = $api->{http}->request($method, $url, $options);
        _unpack($response);
        if ( $response->{success} ) {
            my $reply = eval { $api->{json}->decode($response->{content}) };
            return $reply if ( ref($reply) eq "HASH" );
            $response = {status => NO_ANSWER, content => "the answer was incomplete"};
        }

        my($action, $reason, $detail) = $api->_judge($response);
        if ( $action ne "retry" || $try >= $api->{maxRetries} ) {
            $action = "stop" if ( $action eq "retry" );
            my $why = $HELP{$reason} // "Google's answer was: $detail";
            $why =~ s/%h/$api->{host}/g;
            $why =~ s/%p/$api->{authProgram}/g;
            $why =~ s/\n/  (Details: $detail)\n/ if ( $HELP{$reason} && $detail ne "" );
            return $api->_fail($action, $reason, $response->{status}, "$what failed: $why");
        }

        #
        # The random part keeps several workers from retrying all at once
        #
        my $wait = 2**$try;
        $wait = MAX_WAIT if ( $wait > MAX_WAIT );
        $wait += rand(1);
        my $asked = ($response->{headers} || {})->{"retry-after"} // "";
        $wait = $asked if ( $asked =~ /^\d+$/ && $asked > $wait );
        $api->{log}->(sprintf("%s: %s; trying again in %.0f s", $what, $detail || $reason, $wait));
        $api->{sleep}->($wait);
    }
}

#
# Unpack an answer that was sent compressed, which HTTP::Tiny does not do.
# Damaged data is left as it is, and then fails as an incomplete answer.
#
sub _unpack
{
    my($response) = @_;

    return if ( lc(($response->{headers} || {})->{"content-encoding"} // "") ne "gzip" );
    my $packed = $response->{content};    # memGunzip() changes its argument
    my $content = Compress::Zlib::memGunzip($packed);
    $response->{content} = $content if ( defined($content) );
    return;
}

#
# Decide what to do about a failed request.
#
# Returns the action ("retry", "item" or "stop"), the reason and any detail
# that Google or the network gave.
#
sub _judge
{
    my($api, $response) = @_;
    my $status = $response->{status};

    if ( $status == NO_ANSWER ) {
        my $detail = _oneLine($response->{content});
        return ("stop", "certificate", $detail) if ( $detail =~ /certificate|hostname verification/i );
        return ("stop", "lookup", $detail)
          if ( $detail =~ /name or service not known|name resolution|bad hostname|no address associated/i );
        return ("retry", "noAnswer", $detail);
    }

    #
    # The Drive API sends {"error": {"errors": [{"reason": ...}], ...}}, and
    # the sign-in server sends {"error": reason, "error_description": ...}
    #
    my $reply = eval { $api->{json}->decode($response->{content} // "") };
    my $error = ref($reply) eq "HASH" ? $reply->{error} : undef;
    my($reason, $detail);
    if ( ref($error) eq "HASH" ) {
        my($first) = ref($error->{errors}) eq "ARRAY" ? @{$error->{errors}} : ();
        ($reason, $detail) = (ref($first) eq "HASH" ? $first->{reason} : $error->{status}, $error->{message});
    } elsif ( defined($error) ) {
        ($reason, $detail) = ($error, $reply->{error_description} // $error);
    }
    $reason //= "http$status";
    $detail = _oneLine($detail // "HTTP status $status " . ($response->{reason} // ""));

    my $action = $ACTION{$reason} || ($status == 408 || $status == 429 || $status >= 500 ? "retry" : "item");
    return ($action, $reason, $detail);
}

#
# Record an error.  Returns nothing, so that callers can return its result.
#
sub _fail
{
    my($api, $action, $reason, $status, $message) = @_;

    $api->{error} = {action => $action, reason => $reason, status => $status, message => $message};
    return;
}

###########################################################################
# Small helpers
###########################################################################

#
# Return the string as UTF-8 bytes
#
sub _bytes
{
    my($str) = @_;

    utf8::encode($str) if ( utf8::is_utf8($str) );
    return $str;
}

#
# Return the text as one short line of bytes, for messages
#
sub _oneLine
{
    my $text = _bytes($_[0] // "");

    $text =~ s/[\x00-\x20\x7f]+/ /g;
    $text =~ s/^ | $//g;
    return length($text) > 300 ? substr($text, 0, 300) . "..." : $text;
}

#
# Quote a value for a Drive search
#
sub quote
{
    my($value) = @_;

    $value = _bytes($value);
    $value =~ s/([\\'])/\\$1/g;
    return "'$value'";
}

#
# Escape a value for use as one part of an address
#
sub _escape
{
    my($value) = @_;

    $value =~ s/([^A-Za-z0-9_.~-])/sprintf("%%%02X", ord($1))/ge;
    return $value;
}

1;
