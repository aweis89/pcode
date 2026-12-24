// Written by scripts/known_words.py. Edit that and run it again.

extension PCodeSpeechNames {
    /// Tools and people's names that aren't in the Mac dictionary and are spelled close to a
    /// built-in name ("podman", "Postman"), but are right as heard.
    static let known = Set("""
        acli adguard aguiar aks anglin angulo antlr apm apns appdata appdirs auths aviles avs bson busybox
        caudle chapa checkov chmods classdef clemmons cloudfront cloudinary cloudtrail clouse comeaux
        coursera coursier cpython csi cython czkawka dangelo dataproc directus dirent docgen dotenv dotenvx
        duckett elasticache espinal espino fairley fastai fastar fastavro fastcsv fastify fastlane fastmcp
        fastuuid filebased fio fishman fite flatpak freese fstab gaither gemfile genson geojson giflib gitea
        githooks gitleaks gitlens gitrebase gitui glab glslang goland goplaces gracia graff granados granian
        graphiql graphviz gravatar grogan gson hcloud heilman heim hembree hite homebridge ijson interop
        iops iot ipython ison iter jenv jiri jslint judkins junit ktlint kubeadm kubecolor kubectx kubelet
        kubens kubescape kubeseal kubespec kubuntu libwebsockets lsd lubuntu machado mackup macmon mactop
        macvim manzo matomo matos matson mattos mattox mccombs mccool mccord mccoy meador mongod mongodump
        mongoid mongosh monson mssql napi nelms nemeth nestjs nim nodeenv nodemon nodenv nodered noindex
        nolen nowell noyes npmjs npx numexpr nuxt nvim openapi openbao openbase openblas opencl opencli
        opencv openexr openfga opengl openid openjdk openldap openmp opensolaris openssh openvino openvpn
        openvz openxml pacman pandera pandoc pandya pango pantoja pappas pardo paredes parra patreon pender
        pettigrew phpstan pitre pixman plante pnpx podman pogue poore postback postcss postgis postgre
        postgrejs posthog postmarketos poston postprocess preact preshed promptfoo pstree punycode putman
        pyathena pygithub pygments pyluach pyphen pyqwest pysocks readdir readmes redd reddick redhat redman
        redmine redmon redoc rendon repatch restic rios saml schulte setitem sse sshd ssm sso ssr swiftgen
        swiftlint swiftype tseslint tslint ujson vuex webapi webapp webapps webhook webhooks webp webrtc
        websocat webtorrent webworker webworkers xaml xubuntu yael yarl yml
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
