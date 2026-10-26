package MtbPro::DataAPI::UserBulk;

# 利用者の一括の書き出し・取り込み。取り込みは Enterprise.pack（Movable Type Advanced）の
# 一括処理（MT::Enterprise::BulkCreation）をそのまま使い、本体の users import の扱いにくさを埋める。
#
# 本体（Enterprise.pack）の users export / import で実機（MTA 9.3.0）で分かったこと:
# - 書き出しの CSV は Shift_JIS（日本語の環境。ExportEncoding の既定が UTF-8 でも）
# - 取り込みの register の行は 13 列ちょうどが要る（使うのは 6 列）。足りないと行ごとに失敗する
# - 結果は「登録:n 人…」の文と、失敗した行の文だけ（どの行が通ったか分からない）
#
# ここでは、書き出しは UTF-8 の行（JSON か CSV）、取り込みは JSON の行か CSV（文字コードは推定）を受け、
# 列を補い、行ごとの結果を返す。validateOnly で、書き込まずに確かめられる。

use strict;
use warnings;

use MtbPro::Util qw(require_superuser bool);
use MtbPro::DataAPI::Directory;

my @CSV_HEADER = ( 'command', 'user name', 'new user name', 'display name', 'email', 'language' );
my %COLUMNS = ( register => 13, update => 6, delete => 2 );
my %COUNTED = ( register => 'created', update => 'updated', delete => 'deleted' );
my %KEYS = (
    register => [qw(command name displayName email language password)],
    update   => [qw(command name newName displayName email language)],
    delete   => [qw(command name)],
);

# ---- 書き出し ----

sub export_users {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    # 名前は output（format は mtb の出力形式の --format と重なるので使わない）
    my $format = scalar $app->param('output') || 'json';
    return $app->error( 'output must be json or csv.', 400 ) unless $format =~ /\A(?:json|csv)\z/;

    my @rows;
    for my $u ( MT->model('author')->load( { type => MT::Author::AUTHOR() }, { sort => 'created_on', direction => 'ascend' } ) ) {
        push @rows, {
            command     => 'update',
            name        => $u->name,
            newName     => $u->name,
            displayName => $u->nickname,
            email       => $u->email,
            language    => $u->preferred_language,
            status      => $u->status == MT::Author::ACTIVE() ? 'Active' : 'Disabled',
            ( defined $u->external_id && $u->external_id ne '' ? ( external => \1 ) : () ),
        };
    }
    my %res = ( totalResults => scalar @rows );
    if ( $format eq 'csv' ) {
        require Text::CSV;
        my $csv = Text::CSV->new( { binary => 1, always_quote => 0, eol => "\n" } );
        my $out = '';
        $csv->combine(@CSV_HEADER) and $out .= $csv->string;
        for my $r (@rows) {
            $csv->combine( map { defined $_ ? $_ : '' } @$r{qw(command name newName displayName email language)} )
                and $out .= $csv->string;
        }
        $res{csv} = $out;
    }
    else {
        $res{items} = \@rows;
    }
    \%res;
}

# ---- 取り込み ----

sub import_users {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    MtbPro::DataAPI::Directory::require_enterprise($app) or return;
    return $app->error(
        'Bulk import cannot be used under external user management (users come from LDAP). Use POST /directory/synchronize instead.',
        409
    ) if MtbPro::DataAPI::Directory::_eum();

    my $rows = _rows($app) or return;
    return $app->error( 'No rows to import.', 400 ) unless @$rows;
    my $validate_only = bool( scalar $app->param('validateOnly') ) ? 1 : 0;
    my $mt_auth = ( MT->config->AuthenticationModule || 'MT' ) eq 'MT';

    require MT::Enterprise::BulkCreation;
    my %count = ( created => 0, updated => 0, deleted => 0, failed => 0 );
    my @results;
    for my $row (@$rows) {
        my ( $n, $line ) = @$row;
        my $command = lc( $line->[0] // '' );
        my %r = ( line => $n, command => $command, name => $line->[1] );

        my $problem = _precheck( $command, $line, $mt_auth );
        if ( !$problem ) {
            # 本体の列の検査（利用者名・表示名・メール・言語・パスワード）。書き込みはしない
            my ( undef, $error ) = MT::Enterprise::BulkCreation->_parse_line( [@$line] );
            $problem = $error if $error;
        }
        if ($problem) {
            $count{failed}++;
            push @results, { %r, ok => \0, message => $problem };
            next;
        }
        if ($validate_only) {
            push @results, { %r, ok => \1, message => 'OK (not applied: validateOnly)' };
            next;
        }

        my @messages;
        my $ok = MT::Enterprise::BulkCreation->do_bulk_create(
            App        => $app,
            Line       => [@$line],
            LineNumber => $n,
            Callback   => sub { push @messages, $_[0] },
        );
        if ($ok) {
            $count{ $COUNTED{$command} }++;
            push @results, { %r, ok => \1, message => @messages ? join( ' ', @messages ) : 'OK' };
        }
        else {
            $count{failed}++;
            push @results, { %r, ok => \0, message => MT::Enterprise::BulkCreation->errstr || $messages[-1] || 'Failed' };
        }
    }
    +{  status       => $count{failed} ? 'failed' : 'success',
        validateOnly => $validate_only ? \1 : \0,
        %count,
        results => \@results,
    };
}

# 本体の検査の前に、分かりやすい文で断れるもの（存在・重複・パスワード）
sub _precheck {
    my ( $command, $line, $mt_auth ) = @_;
    return "Unknown command: $command (register, update or delete)" unless $COLUMNS{$command};
    my $name = $line->[1];
    return 'A user name is required.' unless defined $name && $name ne '';
    my $exists = MT->model('author')->exist( { name => $name, type => MT::Author::AUTHOR() } );
    return "A user named '$name' already exists." if $command eq 'register' && $exists;
    return "No user named '$name'." if $command ne 'register' && !$exists;
    return 'An initial password is required (AuthenticationModule is MT).'
        if $command eq 'register' && $mt_auth && !( defined $line->[5] && $line->[5] ne '' );
    if ( $command eq 'update' && defined $line->[2] && $line->[2] ne $name ) {
        return "A user named '$line->[2]' already exists (new user name)."
            if MT->model('author')->exist( { name => $line->[2], type => MT::Author::AUTHOR() } );
    }
    undef;
}

# users（JSON の配列）か file（CSV）から、[行番号, [列…]] の配列を作る
sub _rows {
    my ($app) = @_;
    my $raw = $app->param('users');
    if ( defined $raw && $raw ne '' ) {
        my $data = eval { $app->current_format->{unserialize}->($raw) };
        return $app->error( 'A parameter "users" must be a JSON array of rows.', 400 ) unless ref $data eq 'ARRAY';
        my @rows;
        my $i = 0;
        for my $item (@$data) {
            $i++;
            return $app->error( "Row $i is not an object.", 400 ) unless ref $item eq 'HASH';
            my $command = lc( $item->{command} // '' );
            my $keys    = $KEYS{$command}
                or return $app->error( "Row $i: unknown command \"$command\" (register, update or delete).", 400 );
            my %known = map { $_ => 1 } @$keys;
            my @unknown = grep { !$known{$_} } sort keys %$item;
            return $app->error( "Row $i ($command): unknown keys: @unknown (allowed: @$keys)", 400 ) if @unknown;
            my %v = %$item;
            $v{newName} = $v{name} if $command eq 'update' && !defined $v{newName};
            $v{language} = '' unless defined $v{language};
            my @line = map { defined $v{$_} ? "$v{$_}" : '' } @$keys;
            $line[0] = $command;
            push @line, ('') x ( $COLUMNS{$command} - @line );
            push @rows, [ $i, \@line ];
        }
        return \@rows;
    }

    my ( $fh, $info ) = $app->upload_info('file');
    return $app->error( 'Give the rows as "users" (JSON) or "file" (CSV).', 400 ) unless $fh;
    binmode $fh;
    my $bytes = do { local $/; <$fh> };
    $bytes =~ s/\A\xEF\xBB\xBF//;
    my $encoding = scalar $app->param('encoding') || 'guess';
    require MT::I18N;
    $encoding = MT::I18N::guess_encoding($bytes) || 'utf8' if $encoding eq 'guess';
    require Encode;
    my $text = eval { Encode::decode( $encoding, $bytes ) };
    return $app->error( "Cannot read the file as $encoding.", 400 ) unless defined $text;

    require Text::CSV;
    my $csv = Text::CSV->new( { binary => 1, allow_whitespace => 0 } );
    my @rows;
    my $n = 0;
    for my $physical ( _csv_records($text) ) {
        $n++;
        $csv->parse($physical) or return $app->error( "Line $n is not valid CSV: " . ( $csv->error_input // '' ), 400 );
        my @line = $csv->fields;
        next if $n == 1 && lc( $line[0] // '' ) eq 'command';    # 書き出したものの見出し
        next unless grep { defined && /\S/ } @line;
        my $command = lc( $line[0] // '' );
        # register は 13 列が要るが、使うのは 6 列。足りない分を補う
        push @line, ('') x ( $COLUMNS{$command} - @line ) if $COLUMNS{$command} && @line < $COLUMNS{$command};
        push @rows, [ $n, \@line ];
    }
    \@rows;
}

# 引用符の中の改行を含めて、CSV の1レコードずつに分ける
sub _csv_records {
    my ($text) = @_;
    my ( @out, $buf );
    for my $l ( split /\r\n|\n|\r/, $text, -1 ) {
        $buf = defined $buf ? "$buf\n$l" : $l;
        next if ( $buf =~ tr/"// ) % 2;
        push @out, $buf;
        undef $buf;
    }
    push @out, $buf if defined $buf;
    pop @out while @out && $out[-1] eq '';
    @out;
}

1;
