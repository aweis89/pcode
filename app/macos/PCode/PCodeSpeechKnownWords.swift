// Written by scripts/known_words.py. Edit that and run it again.

extension PCodeSpeechNames {
    /// Tools and people's names that aren't in the Mac dictionary and are spelled close to a
    /// built-in name ("podman", "Postman"), but are right as heard.
    static let known = Set("""
        acli aguiar anglin angulo apm appdirs aviles caudle chapa checkov clemmons cloudfront clouse comeaux
        coursier cython czkawka dangelo dotenv dotenvx duckett espinal espino fairley fastar fastavro
        fastlane fastmcp fastuuid fishman fite freese gaither geojson giflib gitleaks gitui glab glslang
        goplaces gracia graff granados granian graphviz grogan gson hcloud heilman heim hembree hite ijson
        ipython ison jiri judkins ktlint kubeadm kubecolor kubectx kubelet kubeseal libwebsockets lsd macmon
        mactop matos mattos mccombs mongosh monson nelms nestjs nim nodeenv nodenv noyes npx numexpr openapi
        openbao openblas opencl opencv openexr opengl openid openjdk openldap openmp openssh openvino
        openvpn openxml pandera pandoc pandya pappas paredes phpstan pixman podman postgis poston pstree
        putman pyathena pygithub pygments pyluach pyphen pyqwest pysocks reddick rios saml schulte sshd sso
        ssr swiftgen swiftlint ujson vuex webapi webhook webp webrtc websocat xaml yael yarl yml
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
