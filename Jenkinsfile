// Declarative pipeline for orders-api
// Stages: lint + unit tests (parallel) -> build -> Trivy scan -> push to ECR
//         -> deploy to dev (Helm, atomic) -> smoke test -> manual approval -> prod
// Runs on a Kubernetes agent pod (see jenkins/agent-pod.yaml) using the Jenkins Kubernetes plugin.
pipeline {
  agent {
    kubernetes {
      yamlFile 'jenkins/agent-pod.yaml'
      defaultContainer 'tools'
    }
  }

  options {
    timestamps()
    timeout(time: 45, unit: 'MINUTES')
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '30'))
  }

  parameters {
    booleanParam(name: 'SKIP_PROD', defaultValue: false, description: 'Stop after the dev deploy')
  }

  environment {
    AWS_REGION   = 'ap-south-1'
    AWS_ACCOUNT  = credentials('aws-account-id')          // secret text
    ECR_REPO     = 'orders-api'
    REGISTRY     = "${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com"
    IMAGE_TAG    = "${env.GIT_COMMIT.take(7)}-${env.BUILD_NUMBER}"
    IMAGE        = "${REGISTRY}/${ECR_REPO}:${IMAGE_TAG}"
    EKS_CLUSTER  = 'orders-eks'
    CHART        = 'helm/orders-api'
  }

  stages {
    stage('Quality gates') {
      parallel {
        stage('App: lint + unit tests') {
          steps {
            container('python') { dir('app') {
              sh '''
                python -m venv .venv && . .venv/bin/activate
                pip install -q -r requirements-dev.txt
                flake8 src tests
                pytest -q --junitxml=../reports/app-junit.xml
              '''
            } }
          }
        }
        stage('Lambdas: lint + unit tests') {
          steps {
            container('python') { dir('lambdas') {
              sh '''
                python -m venv .venv && . .venv/bin/activate
                pip install -q -r requirements-dev.txt
                flake8 --max-line-length 110 --exclude .venv .
                pytest -q --junitxml=../reports/lambdas-junit.xml
              '''
            } }
          }
        }
        stage('IaC: helm lint + terraform validate') {
          steps {
            sh '''
              helm lint ${CHART} -f ${CHART}/values-prod.yaml
              helm template orders-api ${CHART} -f ${CHART}/values-prod.yaml > /dev/null
            '''
            container('terraform') {
              dir('terraform') {
                sh 'terraform init -backend=false -input=false && terraform validate'
              }
            }
          }
        }
      }
    }

    stage('Build image') {
      steps {
        container('kaniko') {
          // Kaniko builds without a Docker daemon (no privileged pods needed).
          sh '''
            /kaniko/executor --context ${WORKSPACE}/app --dockerfile ${WORKSPACE}/app/Dockerfile \
              --build-arg APP_VERSION=${IMAGE_TAG} \
              --destination ${IMAGE} --no-push --tar-path ${WORKSPACE}/image.tar
          '''
        }
      }
    }

    stage('Security scan (Trivy)') {
      steps {
        container('trivy') {
          // Fail the build on fixable HIGH/CRITICAL CVEs; IaC misconfig scan is report-only
          sh '''
            trivy image --input ${WORKSPACE}/image.tar --severity HIGH,CRITICAL --ignore-unfixed \
              --exit-code 1 --format table
            trivy config --severity HIGH,CRITICAL --exit-code 0 helm/ terraform/
          '''
        }
      }
    }

    stage('Push to ECR') {
      when { branch 'main' }
      steps {
        container('kaniko') {
          // Agent pod uses IRSA, so kaniko's ECR credential helper needs no static keys.
          sh '''
            /kaniko/executor --context ${WORKSPACE}/app --dockerfile ${WORKSPACE}/app/Dockerfile \
              --build-arg APP_VERSION=${IMAGE_TAG} --destination ${IMAGE}
          '''
        }
      }
    }

    stage('Deploy: dev') {
      when { branch 'main' }
      steps {
        script { deploy('dev') }
      }
    }

    stage('Smoke test: dev') {
      when { branch 'main' }
      steps {
        sh 'scripts/smoke-test.sh orders-api orders-dev'
      }
    }

    stage('Approve prod') {
      when { allOf { branch 'main'; expression { !params.SKIP_PROD } } }
      steps {
        timeout(time: 30, unit: 'MINUTES') {
          input message: "Deploy ${IMAGE_TAG} to prod?", ok: 'Deploy', submitter: 'release-managers'
        }
      }
    }

    stage('Deploy: prod') {
      when { allOf { branch 'main'; expression { !params.SKIP_PROD } } }
      steps {
        script { deploy('prod') }
        sh 'scripts/smoke-test.sh orders-api orders-prod'
      }
    }
  }

  post {
    always {
      junit allowEmptyResults: true, testResults: 'reports/*.xml'
      sh 'rm -f image.tar || true'
    }
    success {
      slackSend(color: 'good', message: "orders-api ${IMAGE_TAG} :white_check_mark: ${env.BUILD_URL}")
    }
    failure {
      slackSend(color: 'danger', message: "orders-api build failed :x: ${env.BUILD_URL}")
    }
  }
}

// Helm deploy with --atomic: if pods don't become Ready the release is rolled back automatically.
// After a good deploy the tag is written to SSM so the ECR cleanup Lambda never deletes a running image.
def deploy(String envName) {
  sh """
    aws eks update-kubeconfig --name ${EKS_CLUSTER} --region ${AWS_REGION}
    helm upgrade --install orders-api ${CHART} \
      --namespace orders-${envName} --create-namespace \
      -f ${CHART}/values.yaml -f ${CHART}/values-${envName}.yaml \
      --set image.repository=${REGISTRY}/${ECR_REPO} \
      --set image.tag=${IMAGE_TAG} \
      --atomic --wait --timeout 5m --history-max 10
    kubectl -n orders-${envName} rollout status deploy/orders-api --timeout=120s
    aws ssm put-parameter --name /orders-api/${envName}/deployed-tag \
      --value ${IMAGE_TAG} --type String --overwrite --region ${AWS_REGION}
  """
}
