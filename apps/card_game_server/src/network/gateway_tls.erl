%% 对本机 TLS 证书和私钥做配对性检查
-module(gateway_tls).

-include_lib("public_key/include/public_key.hrl").
-export([validate/2]).

-spec validate(term(), term()) -> ok | {error, {invalid_config, atom(), atom()}}.
validate(CertFile, KeyFile) ->
    maybe
        {ok, PublicKey} ?= read_pem(tls_certfile, CertFile, fun certificate/1),
        {ok, PrivateKey} ?= read_pem(tls_keyfile, KeyFile, fun private_key/1),
        check_pair(PublicKey, PrivateKey)
    end.

read_pem(Name, Path, Decode) when is_list(Path), Path =/= [] ->
    case file:read_file(Path) of
        {ok, Data} ->
            try
                {ok, Decode(public_key:pem_decode(Data))}
            catch
                error:_ -> {error, {invalid_config, Name, invalid_pem}}
            end;
        {error, Reason} ->
            {error, {invalid_config, Name, Reason}}
    end;
read_pem(Name, _, _) ->
    {error, {invalid_config, Name, missing_path}}.

certificate(Entries) ->
    [Leaf | _] = lists:map(fun({'Certificate', Der, not_encrypted}) ->
        public_key:pkix_decode_cert(Der, otp)
    end, Entries),
    Tbs = Leaf#'OTPCertificate'.tbsCertificate,
    Info = Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
    case Info#'OTPSubjectPublicKeyInfo'.subjectPublicKey of
        #'RSAPublicKey'{} = Key -> Key;
        #'ECPoint'{} = Point ->
            Algorithm = Info#'OTPSubjectPublicKeyInfo'.algorithm,
            {Point, Algorithm#'PublicKeyAlgorithm'.parameters}
    end.

private_key([{Type, _, not_encrypted} = Entry])
        when Type =:= 'PrivateKeyInfo'; Type =:= 'RSAPrivateKey'; Type =:= 'ECPrivateKey' ->
    public_key:pem_entry_decode(Entry).

check_pair(PublicKey, PrivateKey) ->
    Challenge = <<"card_game_server TLS startup check">>,
    try
        Signature = public_key:sign(Challenge, sha256, PrivateKey),
        case public_key:verify(Challenge, sha256, Signature, PublicKey) of
            true -> ok;
            false -> {error, {invalid_config, tls_keyfile, key_mismatch}}
        end
    catch
        error:_ -> {error, {invalid_config, tls_keyfile, invalid_key}}
    end.
