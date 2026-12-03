# Jenkins controller: the official LTS image + the plugins + configuration as code.
# Jenkins 2.580 needs Java 21 or newer (there is no jdk17 image); the agents run Temurin 21.
# Built ON cimb-ci-server by scripts/server-setup.sh (there is no Docker on the laptops).
FROM jenkins/jenkins:2.580.3-lts-jdk21
ENV JAVA_OPTS="-Djenkins.install.runSetupWizard=false" \
    CASC_JENKINS_CONFIG=/usr/share/jenkins/casc
COPY plugins.txt /usr/share/jenkins/ref/plugins.txt
# The plugin versions that were installed are kept in the image (plugins-installed.txt).
RUN jenkins-plugin-cli --plugin-file /usr/share/jenkins/ref/plugins.txt \
    && jenkins-plugin-cli --list --plugin-file /usr/share/jenkins/ref/plugins.txt \
       > /usr/share/jenkins/ref/plugins-installed.txt
COPY casc/ /usr/share/jenkins/casc/
