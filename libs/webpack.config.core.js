const webpack = require('webpack')
const path = require('path')
const BundleAnalyzerPlugin = require('webpack-bundle-analyzer').BundleAnalyzerPlugin

module.exports = (env, argv) => {
  const config = {
    entry: './src/LSPlugin.core.ts',
    devtool: 'eval',
    module: {
      rules: [
        {
          test: /\.tsx?$/,
          loader: 'ts-loader',
          options: {
            compiler: require.resolve('./quickjs-typescript.cjs'),
            transpileOnly: true,
            compilerOptions: { declaration: false },
          },
          exclude: /node_modules/,
        },
      ],
    },
    resolve: {
      extensions: ['.tsx', '.ts', '.js'],
    },
    plugins: [
      new webpack.ProvidePlugin({
        process: 'process/browser',
      }),
    ],
    output: {
      library: 'LSPlugin',
      libraryTarget: 'umd',
      filename: 'lsplugin.core.js',
      path: path.resolve(__dirname, '../resources/js'),
    },
  }

  if (argv.mode === 'production') {
    delete config.devtool
    if (env?.analyze) config.plugins.push(new BundleAnalyzerPlugin())
  }

  return config
}